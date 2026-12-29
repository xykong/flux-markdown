import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

final class Round19SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r19-shared")
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        ErrorFeedback.isQuickLookProcessOverrideForTesting = nil
        ErrorFeedback.quickLookReportSenderForTesting = nil
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.resetReceivedHandoffDeduplicationForTesting()
        ErrorFeedback.showFollowUp = nil
        IncidentReportWindow.defaultMetadataInspectorForTesting = nil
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

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.markdownquicklook.r19.\(UUID().uuidString)"
        isolatedDefaultSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeIsolatedController() -> PreviewViewController {
        let storeURL = isolation.rootDirectory.appendingPathComponent("prefs-\(UUID().uuidString).plist")
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: storeURL, alwaysReload: false),
            localStore: makeIsolatedDefaults(),
            migrateFromAppGroup: false,
            history: nil,
            reportSaveFailures: false
        )
        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        vc.fileRevealer = { _ in }
        vc.readingDocumentOpener = { _, cb in cb(true) }
        vc.searchDocumentOpener = { _, cb in cb(true) }
        vc.eventMonitorInstaller = { _, _ in nil }
        vc.eventMonitorRemover = { _ in }
        vc.view.frame = NSRect(x: 0, y: 0, width: 760, height: 520)
        _ = vc.view
        vc.webView?.stopLoading()
        return vc
    }

    private func makeRevision(inode: UInt64 = 42, size: UInt64, sec: Int) -> PreviewFileRevision {
        PreviewFileRevision.syntheticForTesting(size: size, modifiedSec: sec, inode: inode)
    }

    // MARK: - Q19-01: Replacement file appearing right before ENOENT failure returns is NOT marked failed unread

    func testQ19_01_ReplacementFileAppearingAfterOpenFailureIsReadOnNextProductionPoll() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q19-01.md")
        try "# Original A\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }
        let prepExp = expectation(description: "prepare A")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Inject two ENOENT open failures; on the second failure (automatic retry), restore
        // replacement file R BEFORE throwing ENOENT so a fallback stat would have seen R.
        let replacementText = "# Replacement R Fresh Content\n"
        var injectedFailureCount = 0
        vc.reloadFileReaderForTesting = { url, _, _, _, _, _, _, _ in
            injectedFailureCount += 1
            if injectedFailureCount == 1 {
                try? FileManager.default.removeItem(at: url)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
            } else {
                try replacementText.write(to: url, atomically: true, encoding: .utf8)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
            }
        }

        // Poll 1: fails ENOENT -> grants 1 automatic retry.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { injectedFailureCount == 1 && vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }) })

        // Poll 2: automatic retry runs, creates R, then throws ENOENT.
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil { injectedFailureCount == 2 })
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        // Resume production polling WITHOUT any further write to disk!
        vc.reloadFileReaderForTesting = nil
        var prodReads = 0
        vc.onProductionContentReadAttemptForTesting = { prodReads += 1 }
        vc.triggerFollowPollTickForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            prodReads >= 1
                && vc.pendingMarkdownForTesting == replacementText
                && !vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload })
        }, "Replacement file R must be read and displayed without a further write")
    }

    // MARK: - Q19-02: Follow resamples same-inode/same-size rewrite instead of publishing corrupted 2-byte window

    func testQ19_02_FollowResamplesSameSizeInPlaceRewriteAndAdvancesOnPureAppend() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q19-02.md")
        let windowSize = MarkdownPreviewPolicy.readLimit(for: fileURL) // 2 MiB
        let initialData = Data(repeating: UInt8(ascii: "x"), count: windowSize + 12) + Data("\n\nok".utf8)
        try initialData.write(to: fileURL)

        // Exercise PreviewFileReader.readTail directly with beforeFinalTailSeekForTesting performing
        // a same-inode, same-size overwrite with changed mtime: changedDuringRead MUST be true.
        var didRewrite = false
        let rewrittenData = Data(repeating: UInt8(ascii: "z"), count: windowSize + 16)
        let unstableSnap = try PreviewFileReader.readTail(
            fileURL,
            window: windowSize,
            beforeFinalTailSeekForTesting: {
                didRewrite = true
                let fd = Darwin.open(fileURL.path, O_WRONLY)
                XCTAssertGreaterThanOrEqual(fd, 0)
                if fd >= 0 {
                    defer { Darwin.close(fd) }
                    rewrittenData.withUnsafeBytes { raw in
                        var written = 0
                        while written < raw.count {
                            let n = Darwin.write(fd, raw.baseAddress!.advanced(by: written), raw.count - written)
                            if n <= 0 { break }
                            written += n
                        }
                    }
                    var times = [timespec(tv_sec: time(nil) + 5, tv_nsec: 0), timespec(tv_sec: time(nil) + 5, tv_nsec: 0)]
                    _ = Darwin.futimens(fd, &times)
                }
            }
        )
        XCTAssertTrue(didRewrite)
        XCTAssertTrue(unstableSnap.changedDuringRead)
        // Q21-02 byte-level scan verification detects the in-place byte overwrite directly,
        // flagging tailTruncatedOrReplaced = true even when file size and inode stay unchanged.
        XCTAssertTrue(unstableSnap.tailTruncatedOrReplaced)
        XCTAssertEqual(unstableSnap.content, "zz")

        // Stable read after rewrite starts at byte 16 and returns full W-byte window.
        let stableSnap = try PreviewFileReader.readTail(fileURL, window: windowSize)
        XCTAssertFalse(stableSnap.changedDuringRead)
        XCTAssertEqual(stableSnap.startByte, 16)
        XCTAssertEqual(stableSnap.content.utf8.count, windowSize)

        // Now verify PreviewViewController in Follow mode resamples on unstableSnap instead of
        // replacing the committed preview with "zz", and still advances on pure append-only growth.
        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.setWebViewLoadedForTesting(true)
        vc.view.setFrameSize(NSSize(width: 900, height: 700))
        vc.viewDidLayout()
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: "# Committed Baseline\n",
                isTruncated: true,
                revision: self.makeRevision(size: UInt64(initialData.count), sec: 100),
                changedDuringRead: false
            )
        }
        var renderedContents: [String] = []
        vc.asyncScriptRunnerForTesting = { _, done in
            if let cur = vc.pendingMarkdownForTesting { renderedContents.append(cur) }
            done(.success(["status": ["status": "completed"]]))
        }
        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        var readCalls = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
            XCTAssertTrue(following)
            readCalls += 1
            return readCalls == 1 ? unstableSnap : stableSnap
        }
        vc.startFollowingForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            readCalls >= 2 && vc.pendingMarkdownForTesting?.utf8.count == windowSize
        }, "Follow must resample same-size in-place rewrite and commit full W-byte stable window")
        XCTAssertFalse(renderedContents.contains("zz"), "Corrupted 2-byte window must never be rendered")

        // Verify pure append-only growth still advances immediately without resample.
        let appendFile = isolation.rootDirectory.appendingPathComponent("q19-02-append.md")
        try Data("line1\nline2\n".utf8).write(to: appendFile)
        let appendSnap = try PreviewFileReader.readTail(
            appendFile,
            window: 4096,
            beforeFinalTailSeekForTesting: {
                if let fh = try? FileHandle(forWritingTo: appendFile) {
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: Data("line3\n".utf8))
                    try? fh.close()
                }
            }
        )
        XCTAssertFalse(appendSnap.changedDuringRead, "Pure append-only growth must keep changedDuringRead = false")
        XCTAssertFalse(appendSnap.tailTruncatedOrReplaced)
    }

    // MARK: - Q19-03: Stopping Follow before rendererReady never displays tail in compact mode

    func testQ19_03_StoppingFollowBeforeRendererReadyRendersHeadInCompactMode() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q19-03.md")
        try "# Placeholder\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.view.setFrameSize(NSSize(width: 900, height: 700))
        vc.viewDidLayout()
        // Keep WebView NOT ready (delay rendererReady handshake).
        vc.setWebViewLoadedForTesting(false)

        let totalSize = UInt64(MarkdownPreviewPolicy.readLimit(for: fileURL) + 4096)
        let headContent = "# Head Window Start\n"
        let tailContent = "TAIL-ONLY-CONTENT\n"
        vc.prepareFileReaderForTesting = { _, _, _ in
            PreviewFileReader.Snapshot(
                content: headContent,
                isTruncated: true,
                revision: self.makeRevision(size: totalSize, sec: 100),
                startByte: 0,
                startLine: 0,
                changedDuringRead: false
            )
        }
        let prepExp = expectation(description: "prepare >2MiB head")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertEqual(vc.windowStartByteForTesting, 0)
        XCTAssertTrue(vc.previewIsTruncatedForTesting)

        // Start Follow while rendererReady is still delayed, holding the tail read mid-flight.
        let tailEntered = expectation(description: "tail read entered")
        let releaseTail = DispatchSemaphore(value: 0)
        vc.reloadFileReaderForTesting = { _, _, _, _, _, following, _, _ in
            if following {
                tailEntered.fulfill()
                _ = releaseTail.wait(timeout: .now() + 5.0)
                return PreviewFileReader.Snapshot(
                    content: tailContent,
                    isTruncated: false,
                    revision: self.makeRevision(size: totalSize, sec: 100),
                    startByte: 4096,
                    startLine: 200,
                    changedDuringRead: false
                )
            }
            return PreviewFileReader.Snapshot(
                content: headContent,
                isTruncated: true,
                revision: self.makeRevision(size: totalSize, sec: 100),
                startByte: 0,
                startLine: 0,
                changedDuringRead: false
            )
        }
        vc.startFollowingForTesting()
        wait(for: [tailEntered], timeout: 5.0)

        // Shrink into compact mode BEFORE the tail read returns (stops Follow).
        vc.view.setFrameSize(NSSize(width: 240, height: 240))
        vc.viewDidLayout()
        XCTAssertFalse(vc.isFollowEnabledForTesting)

        // Release the held tail read and let main queue drain.
        releaseTail.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        // Deliver rendererReady handshake and inspect the first visible render submission!
        var firstRenderedJS: String?
        vc.asyncScriptRunnerForTesting = { js, done in
            if firstRenderedJS == nil { firstRenderedJS = js }
            done(.success(["status": ["status": "completed"]]))
        }
        vc.deliverRendererReadyHandshakeForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { firstRenderedJS != nil })
        XCTAssertEqual(vc.windowStartByteForTesting, 0, "Compact mode must render starting at byte zero")
        XCTAssertTrue(vc.previewIsTruncatedForTesting, "Compact mode must show head truncation limit")
        XCTAssertEqual(vc.pendingMarkdownForTesting, headContent)
        XCTAssertFalse(firstRenderedJS?.contains("TAIL-ONLY-CONTENT") ?? true, "Tail content must never render in compact mode")
    }

    // MARK: - Q19-04: Direct GitHub feedback preserves .unconfirmed across broker lease expiry and retries

    func testQ19_04_DirectGitHubFeedbackPreservesUnconfirmedStatusAndOperationID() throws {
        let coord = FeedbackHandoffBrokerCoordinator(ttl: 300, inFlightLeaseTimeout: 0.12)
        let brokerMainQueue = DispatchQueue(label: "com.flux.r19.q19-04.broker-main")
        let launcher = DirectFeedbackIssueLauncher(coordinator: coord, openerQueue: brokerMainQueue)

        let incident = ErrorIncident(kind: .renderer, source: .quicklook, stage: "display")
        let draft = IncidentDraft(incident)
        draft.notes = "Direct feedback test"

        let openerStarted = expectation(description: "opener started")
        let releaseOpener = DispatchSemaphore(value: 0)
        var openCount = 0
        let openLock = NSLock()

        var observedOperationIDs: [UUID?] = []
        var fallbackStates: [Bool] = []

        ErrorFeedback.isQuickLookProcessOverrideForTesting = true
        ErrorFeedback.followRepliesEnabled = { false }
        ErrorFeedback.quickLookReportOutcomeSenderForTesting = { data, transport, completion in
            XCTAssertEqual(transport, .directGitHub)
            let req = IncidentFeedbackRequest.decode(data)
            observedOperationIDs.append(req?.operationID)
            launcher.launchWithStatus(
                requestData: data,
                opener: { _ in
                    openLock.lock()
                    openCount += 1
                    let first = (openCount == 1)
                    openLock.unlock()
                    if first {
                        openerStarted.fulfill()
                        _ = releaseOpener.wait(timeout: .now() + 2.0)
                    }
                    return true
                }
            ) { status in
                let mapped: SearchLaunchOutcome
                switch status {
                case .confirmed: mapped = .confirmed
                case .confirmedTrackingPending: mapped = .confirmedTrackingPending
                case .unconfirmed: mapped = .unconfirmedTimeout
                case .failed: mapped = .failed
                }
                DispatchQueue.main.async { completion(mapped) }
            }
        }

        // First attempt: broker opener blocks past the 0.12s lease -> replies .unconfirmed -> .unconfirmedTimeout.
        let fail1 = expectation(description: "first unconfirmed")
        ErrorFeedback.report(draft, review: false, onDeliveryFailure: { _, unconfirmed in
            fallbackStates.append(unconfirmed)
            fail1.fulfill()
        }, openURL: { _ in false })
        wait(for: [openerStarted], timeout: 3.0)
        wait(for: [fail1], timeout: 3.0)

        // Second attempt (retry while expired lease is deduplicated): MUST keep SAME operationID and report unconfirmed!
        let fail2 = expectation(description: "second unconfirmed")
        ErrorFeedback.report(draft, review: false, onDeliveryFailure: { _, unconfirmed in
            fallbackStates.append(unconfirmed)
            fail2.fulfill()
        }, openURL: { _ in false })
        wait(for: [fail2], timeout: 3.0)

        // Third attempt: STILL keeps SAME operationID and NEVER launches a second browser form!
        let fail3 = expectation(description: "third unconfirmed")
        ErrorFeedback.report(draft, review: false, onDeliveryFailure: { _, unconfirmed in
            fallbackStates.append(unconfirmed)
            fail3.fulfill()
        }, openURL: { _ in false })
        wait(for: [fail3], timeout: 3.0)

        releaseOpener.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(observedOperationIDs.count, 3)
        XCTAssertNotNil(observedOperationIDs[0])
        XCTAssertEqual(observedOperationIDs[0], observedOperationIDs[1], "First retry must retain operationID")
        XCTAssertEqual(observedOperationIDs[0], observedOperationIDs[2], "Second retry must retain operationID")
        XCTAssertEqual(fallbackStates, [true, true, true], "All unconfirmed attempts must present unconfirmed fallback")
        XCTAssertEqual(openCount, 1, "Delayed original open plus retries must open at most ONE GitHub form")
    }

    // MARK: - Q19-05: Unclosed fence inside YAML front matter does not hide real body images

    func testQ19_05_FenceInsideYAMLFrontMatterDoesNotHideBodyImages() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q19-05", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let okPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")!
        let okURL = dir.appendingPathComponent("ok.png")
        let fencedURL = dir.appendingPathComponent("fenced.png")
        try okPNG.write(to: okURL)
        try okPNG.write(to: fencedURL)
        let mdURL = dir.appendingPathComponent("doc.md")

        let markdown = """
        ---
        description: |
          ```swift
        ---

        ![plot](ok.png)

        ```markdown
        ![ignored](fenced.png)
        ```
        """
        try markdown.write(to: mdURL, atomically: true, encoding: .utf8)

        // Byte-zero window (default stripLeadingFrontMatter: true): resolves ok.png, keeps fenced.png masked!
        let analysis = MarkdownImageDataCollector.analyze(
            from: mdURL,
            content: markdown,
            includeInlinePayload: true,
            stripLeadingFrontMatter: true
        )
        let resolvedNames = Set(analysis.authorizedResources.map { $0.canonicalURL.lastPathComponent })
        XCTAssertTrue(resolvedNames.contains("ok.png"), "Body image after YAML front matter containing ```swift must resolve")
        XCTAssertFalse(resolvedNames.contains("fenced.png"), "Real body fenced code block image must stay masked")
        XCTAssertFalse(analysis.inlinePayload.isEmpty)

        // Tail window (stripLeadingFrontMatter: false): leading `---` is NOT front matter.
        let tailAnalysis = MarkdownImageDataCollector.analyze(
            from: mdURL,
            content: markdown,
            includeInlinePayload: false,
            stripLeadingFrontMatter: false
        )
        XCTAssertTrue(tailAnalysis.authorizedResources.isEmpty, "Non-byte-zero tail window must not strip leading ---")

        // Unmatched front matter delimiter (`---` with no closing `---`): left unchanged!
        let unmatched = "---\n```swift\n![nope](ok.png)\n"
        let unmatchedAnalysis = MarkdownImageDataCollector.analyze(
            from: mdURL,
            content: unmatched,
            includeInlinePayload: false,
            stripLeadingFrontMatter: true
        )
        XCTAssertTrue(unmatchedAnalysis.authorizedResources.isEmpty, "Unmatched front-matter delimiter must remain unstripped")
    }

    // MARK: - Q19-06 & Q19-08: New preview B does not inherit A's unstable retry count; work item deallocates cleanly

    func testQ19_06_And_Q19_08_NewPreviewDoesNotInheritRetryCountAndResampleWorkItemDoesNotLeak() throws {
        let fileA = isolation.rootDirectory.appendingPathComponent("q19-06-a.md")
        let fileB = isolation.rootDirectory.appendingPathComponent("q19-06-b.md")
        try "# Doc A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.setWebViewLoadedForTesting(true)
        vc.asyncScriptRunnerForTesting = { _, done in
            done(.success(["status": ["status": "completed"]]))
        }

        // Prepare document A.
        let prepA = expectation(description: "prepare A")
        vc.preparePreviewOfFile(at: fileA) { _ in prepA.fulfill() }
        wait(for: [prepA], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Let A return two unstable reads so it schedules its second 50ms resample delay.
        var aReads = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            aReads += 1
            return PreviewFileReader.Snapshot(
                content: "# Partial A\n",
                isTruncated: false,
                revision: self.makeRevision(inode: 101, size: 12, sec: 200 + aReads),
                changedDuringRead: true
            )
        }
        vc.triggerAutoPollReloadForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { aReads == 2 && vc.lastScheduledUnstableResampleWorkItemForTesting != nil })
        weak var cancelledWorkItem = vc.lastScheduledUnstableResampleWorkItemForTesting
        XCTAssertNotNil(cancelledWorkItem)

        // Switch to document B during A's second 50ms resample delay!
        let prepB = expectation(description: "prepare B")
        vc.reloadFileReaderForTesting = nil
        vc.preparePreviewOfFile(at: fileB) { _ in prepB.fulfill() }
        wait(for: [prepB], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })

        // Verify cancelled work item from A is released after its 50ms deadline (Q19-08).
        XCTAssertTrue(waitUntil(timeout: 2.0) { cancelledWorkItem == nil }, "Cancelled resample DispatchWorkItem must not retain itself")

        // Now B receives ONE unstable read followed by ONE stable read: MUST succeed with ZERO EAGAIN incident!
        var bReads = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            bReads += 1
            if bReads == 1 {
                return PreviewFileReader.Snapshot(
                    content: "# Partial B\n",
                    isTruncated: false,
                    revision: self.makeRevision(inode: 202, size: 12, sec: 300),
                    changedDuringRead: true
                )
            }
            return PreviewFileReader.Snapshot(
                content: "# Stable B Final\n",
                isTruncated: false,
                revision: self.makeRevision(inode: 202, size: 17, sec: 301),
                changedDuringRead: false
            )
        }
        vc.triggerAutoPollReloadForTesting()
        XCTAssertTrue(waitUntil(timeout: 5.0) { bReads == 2 && vc.pendingMarkdownForTesting == "# Stable B Final\n" },
                      "Document B must start with a fresh unstable retry budget and succeed on retry")
        XCTAssertFalse(vc.currentAllNoticesForTesting().contains(where: { $0.failureKind == .reload }),
                       "Document B must not surface EAGAIN or backoff after 1 unstable + 1 stable read")
        weak var completedWorkItem = vc.lastScheduledUnstableResampleWorkItemForTesting
        XCTAssertTrue(waitUntil(timeout: 2.0) { completedWorkItem == nil }, "Completed resample DispatchWorkItem must not retain itself")
    }

    // MARK: - Q19-07: Routine poll defers while pending manual Cmd+R resample owns reload

    func testQ19_07_RoutinePollDoesNotCancelPendingManualReloadResample() throws {
        let fileURL = isolation.rootDirectory.appendingPathComponent("q19-07.md")
        let body = "# Same Content\n"
        try body.write(to: fileURL, atomically: true, encoding: .utf8)

        let vc = makeIsolatedController()
        defer { vc.viewWillDisappear() }
        vc.setWebViewLoadedForTesting(true)
        var renderCount = 0
        vc.asyncScriptRunnerForTesting = { _, done in
            renderCount += 1
            done(.success(["status": ["status": "completed"]]))
        }
        let prepExp = expectation(description: "prepare")
        vc.preparePreviewOfFile(at: fileURL) { _ in prepExp.fulfill() }
        wait(for: [prepExp], timeout: 5.0)
        XCTAssertTrue(waitUntil { vc.hasCommittedUsableRenderForTesting })
        let baselineRenders = renderCount

        let rev = try PreviewFileReader.revision(at: fileURL)
        var readCalls = 0
        vc.reloadFileReaderForTesting = { _, _, _, _, _, _, _, _ in
            readCalls += 1
            return PreviewFileReader.Snapshot(
                content: body,
                isTruncated: false,
                revision: rev,
                changedDuringRead: readCalls == 1
            )
        }

        var manualOutcomes: [QuickLookReloadOutcome] = []
        vc.triggerManualReloadForTesting { outcome in
            manualOutcomes.append(outcome)
        }

        // Wait until the first unstable read schedules its 50ms resample, then fire a routine poll tick!
        XCTAssertTrue(waitUntil(timeout: 2.0) { readCalls == 1 && vc.lastScheduledUnstableResampleWorkItemForTesting != nil })
        vc.triggerFollowPollTickForTesting()

        // Resample completes with identical stable bytes -> must force-render ONCE and succeed ONCE!
        XCTAssertTrue(waitUntil(timeout: 5.0) { manualOutcomes.count == 1 })
        XCTAssertEqual(manualOutcomes, [.succeeded], "Routine poll must not cancel pending manual Cmd+R reload")
        XCTAssertEqual(renderCount, baselineRenders + 1, "Manual reload resample must preserve force=true and render once")
    }

    // MARK: - Q19-09: Deferred ZIP rebuild wakes up when another window frees a global prepare slot

    func testQ19_09_DeferredZipRebuildWakesWhenSiblingWindowReleasesSlot() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q19-09", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        func makeDraft(name: String, body: String) throws -> IncidentDraft {
            let url = dir.appendingPathComponent(name)
            try body.write(to: url, atomically: true, encoding: .utf8)
            let incident = ErrorIncident(kind: .renderer, source: .app, stage: "display")
            let draft = IncidentDraft(incident)
            draft.includeDiagnostics = true
            draft.includeDocument = true
            draft.materialContext = FeedbackMaterialContext(
                document: body,
                sample: nil,
                originalURL: url,
                provenance: "test",
                displayName: name
            )
            return draft
        }

        // Window 5 prepares cleanly first and sits idle.
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }
        let idleDraft = try makeDraft(name: "idle.md", body: "# Idle Doc\n")
        let idleWindow = IncidentReportWindow(draft: idleDraft)
        defer { idleWindow.window?.close() }
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            !idleWindow.isPreparingForTesting && idleWindow.isRevealEnabledForTesting
        })

        // Occupy all 4 global prepare slots using 4 sibling windows blocked inside their metadata inspector.
        let slotGate = DispatchSemaphore(value: 0)
        let enteredLock = NSLock()
        var enteredSlots = 0
        var siblingWindows: [IncidentReportWindow] = []
        defer {
            for _ in 0..<4 { slotGate.signal() }
            for win in siblingWindows { win.window?.close() }
        }
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in
            let queueLabel = String(cString: __dispatch_queue_get_label(nil))
            guard queueLabel.contains("FeedbackAttachmentPrepare") else {
                return .absent
            }
            enteredLock.lock()
            enteredSlots += 1
            enteredLock.unlock()
            _ = slotGate.wait(timeout: .now() + 8.0)
            return .absent
        }
        for i in 1...4 {
            let d = try makeDraft(name: "busy-\(i).md", body: "# Busy \(i)\n")
            let win = IncidentReportWindow(draft: d)
            siblingWindows.append(win)
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            enteredLock.lock(); defer { enteredLock.unlock() }
            return enteredSlots == 4
        }, "All 4 global ZIP prepare slots must be occupied")

        // Edit notes in the idle 5th report while all 4 global slots are busy -> defers ZIP rebuild.
        IncidentReportWindow.defaultMetadataInspectorForTesting = { _ in .absent }
        idleWindow.simulateNotesEditForTesting("Updated notes while slots busy")
        XCTAssertFalse(idleWindow.isRevealEnabledForTesting)

        // Release ONE sibling slot -> the idle 5th window MUST wake automatically and make ZIP reviewable!
        slotGate.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            !idleWindow.isPreparingForTesting && idleWindow.isRevealEnabledForTesting
        }, "Deferred ZIP rebuild must wake automatically when a sibling window releases a slot")
        for _ in 0..<3 { slotGate.signal() }
    }

    // MARK: - Q19-10: Valid long report filenames (213, 214, 255 bytes) succeed atomically with no temp leftovers

    func testQ19_10_PrivateFileWriterHandlesValidLongFilenamesUpTo255Bytes() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("q19-10", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        for totalLength in [213, 214, 255] {
            let ext = ".md"
            let stem = String(repeating: "a", count: totalLength - ext.utf8.count)
            let name = stem + ext
            XCTAssertEqual(name.utf8.count, totalLength)
            let dest = dir.appendingPathComponent(name)

            let payloadV1 = Data("report-v1-\(totalLength)".utf8)
            try PrivateFileWriter.writeAtomic(payloadV1, to: dest)
            XCTAssertEqual(try Data(contentsOf: dest), payloadV1)

            // Replace existing file of same long length.
            let payloadV2 = Data("report-v2-\(totalLength)".utf8)
            try PrivateFileWriter.writeAtomic(payloadV2, to: dest)
            XCTAssertEqual(try Data(contentsOf: dest), payloadV2)
        }

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        XCTAssertTrue(leftovers.isEmpty, "Atomic save must leave zero temporary files: \(leftovers)")
    }

    // MARK: - W19-03 Swift Assembler Pair: Unavailable selected image with inactive <source> fails assembly

    func testW19_03_SwiftAssemblerRejectsUnavailableSelectedPictureWhenNoUsableFallbackExists() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("w19-03", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let handler = LocalSchemeHandler()
        _ = handler.setAuthorizedResources([], baseDirectory: dir)
        let snapshot = handler.currentAuthorizedResourcesSnapshot()

        // Grouped selected slot (as emitted by fixed html-export.ts when <source media="not all"> is inactive):
        // missing local screen.png MUST fail assembly instead of emitting src="".
        let missingSelectedPkg = HTMLExportPackage(
            html: "<picture><source media=\"not all\" srcset=\"https://example.org/print.png\"><img src=\"__TOK_0__\"></picture>",
            slots: [
                ExportImageSlot(
                    token: "__TOK_0__",
                    attribute: "src",
                    required: false,
                    candidates: [
                        ExportImageCandidate(url: "local-md://docs/screen.png", descriptor: nil, isLocal: true, fragment: nil, selected: true)
                    ],
                    groupId: "pic-0"
                )
            ]
        )
        let missingResult = HTMLExportAssembler.assemble(package: missingSelectedPkg, snapshot: snapshot)
        if case .success = missingResult {
            XCTFail("Expected assembly to fail when the only usable picture representation is unavailable")
        }

        // Loaded active non-local source + optional unused fallback (groupId: nil, required: false):
        // missing unused fallback MUST still permit assembly to succeed.
        let activeFallbackPkg = HTMLExportPackage(
            html: "<picture><source media=\"all\" srcset=\"https://example.org/active.png\"><img src=\"__TOK_0__\"></picture>",
            slots: [
                ExportImageSlot(
                    token: "__TOK_0__",
                    attribute: "src",
                    required: false,
                    candidates: [
                        ExportImageCandidate(url: "local-md://docs/unused.png", descriptor: nil, isLocal: true, fragment: nil, selected: false)
                    ],
                    groupId: nil
                )
            ]
        )
        let activeResult = HTMLExportAssembler.assemble(package: activeFallbackPkg, snapshot: snapshot)
        guard case .success(let html) = activeResult else {
            return XCTFail("Expected assembly to succeed when an active non-local source is present and only an unused fallback is missing")
        }
        XCTAssertTrue(html.contains("https://example.org/active.png"))
    }
}
