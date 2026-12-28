import AppKit
import Foundation
import WebKit
import XCTest

final class Round48HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r48-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        resetAllHostHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        resetAllHostHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllHostHooks() {
        MainActor.assumeIsolated {
            GeneralFeedbackDraftStore.shared.reset()
            GeneralFeedbackDraftStore.shared.resetRecoveryPersistenceForTesting()
            GeneralFeedbackDraftStore.shared.openMaterialsWindowHandlerForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.recoveredDraftReadTimeoutForTesting = nil
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            FeedbackMaterialWindow.spillFileReaderForTesting = nil
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
            FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = nil
            FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = nil
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeSpillState(
        sampleText: String,
        notes: String,
        textEditRevision: UInt64 = 1,
        stateVersion: UUID = UUID()
    ) -> FeedbackMaterialWindow.PreservedMaterialState {
        let snapID = UUID()
        return FeedbackMaterialWindow.PreservedMaterialState(
            stateVersion: stateVersion,
            activeSnapshotID: snapID,
            liveParentOwnerSnapshotID: snapID,
            sampleSlot: .init(
                text: sampleText,
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "sample.md",
                resources: []
            ),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: true,
            diagnosticsEditRevision: 4,
            diagnosticsContentRevision: 4,
            explicitDiagnosticsChoice: true,
            userEditedDiagnostics: true,
            customDiagnostics: "RECOVERED-DIAG",
            notes: notes,
            textEditRevision: textEditRevision,
            notesCopiedFromParent: false
        )
    }

    // MARK: - F-01 (P1): Post-release ZIP readback failure surfaces detached recovery and stays in termination drain after window closes

    @MainActor
    func testF01_PostReleaseZIPReadbackFailureSurfacesDetachedRecoveryAndTracksTerminationDrainAfterClose() throws {
        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed, scope: UUID(), environment: [:], settings: [:])
        let draft = IncidentDraft(incident)
        let win = FeedbackMaterialWindow(draft)
        if let nsWin = win.window {
            nsWin.isReleasedWhenClosed = false
            openedWindows.append(nsWin)
        }

        let pkg = try FeedbackReproduction.prepare(
            source: "# Reproduction sample\n",
            mode: "sample",
            diagnostics: "safe diagnostics",
            incident: incident.id,
            originalURL: nil,
            resources: []
        )
        let destA = isolation.rootDirectory.appendingPathComponent("f01-first.zip")
        let destRetry = isolation.rootDirectory.appendingPathComponent("f01-retry.zip")

        let verifyEntered = NSLock()
        var enteredVerify = false
        let releaseVerify = DispatchSemaphore(value: 0)
        defer { releaseVerify.signal() }

        win.beforeZIPPostReleaseVerifyHookForTesting = { dest in
            if dest.standardizedFileURL == destA.standardizedFileURL {
                verifyEntered.lock()
                enteredVerify = true
                verifyEntered.unlock()
                _ = releaseVerify.wait(timeout: .now() + 5.0)
            }
        }

        var detachedIncident: ErrorIncident?
        var detachedDestination: URL?
        var detachedRetryAction: (() -> Void)?
        win.detachedZIPSaveFailurePresenterForTesting = { inc, dest, _, retry in
            detachedIncident = inc
            detachedDestination = dest
            detachedRetryAction = retry
        }

        // Invoke writePackageAsync WITHOUT a completion callback (matching saveZIP()).
        win.writePackageAsync(to: destA, package: pkg)

        XCTAssertTrue(waitUntil(timeout: 5.0) {
            verifyEntered.lock()
            defer { verifyEntered.unlock() }
            return enteredVerify
        }, "F-01: Must enter off-main post-release verification")

        // While post-release verification is in flight, termination drain MUST still see a pending write!
        XCTAssertTrue(
            DestinationPublicationQueue.shared.hasPendingConfirmedWrites,
            "F-01: Post-release ZIP verification must keep DestinationPublicationQueue active for quit drain"
        )

        // Close the materials window AND corrupt/replace the saved ZIP before verification reads back!
        win.window?.close()
        XCTAssertTrue(win.isClosedForTesting)
        try Data("tampered-after-release".utf8).write(to: destA, options: .atomic)

        // Release verification hook -> must invoke detached recovery AND settle termination drain token!
        releaseVerify.signal()
        XCTAssertTrue(
            waitUntil(timeout: 5.0) { detachedIncident != nil && !DestinationPublicationQueue.shared.hasPendingConfirmedWrites },
            "F-01: Failed post-release readback after close must invoke detached failure recovery and settle drain token"
        )
        XCTAssertEqual(detachedIncident?.stage, "material-zip-verify")
        XCTAssertEqual(detachedDestination?.standardizedFileURL, destA.standardizedFileURL)
        let retry = try XCTUnwrap(detachedRetryAction)

        // Executing the detached retry action to a clean folder must succeed and produce a valid ZIP!
        var retryOutcome: Result<URL, Error>?
        FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = { destRetry }
        FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = { retryOutcome = $0 }
        retry()
        XCTAssertTrue(waitUntil(timeout: 5.0) { retryOutcome != nil })
        if case .success(let savedURL) = retryOutcome {
            XCTAssertEqual(savedURL.standardizedFileURL, destRetry.standardizedFileURL)
            let bytes = try Data(contentsOf: destRetry)
            XCTAssertEqual(bytes.prefix(2), Data([0x50, 0x4b]))
        } else {
            XCTFail("F-01: Expected detached retry to save valid ZIP, got \(String(describing: retryOutcome))")
        }
    }

    // MARK: - F-02 (P2): Open-window partial recovery with 1 readable spill + 1 damaged sibling keeps parent gate active

    @MainActor
    func testF02_OpenMaterialsWindowPartialRecoveryWithDamagedSiblingKeepsParentRecoveryGateActive() throws {
        let spillDir = isolation.rootDirectory.appendingPathComponent("f02-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let incidentID = UUID()
        let readableState = makeSpillState(
            sampleText: "# Readable Open Window Sample",
            notes: "Readable spill notes",
            textEditRevision: 4
        )
        let goodURL = spillDir.appendingPathComponent("\(incidentID.uuidString).json")
        let badURL = spillDir.appendingPathComponent("\(incidentID.uuidString).new-draft.json")
        try JSONEncoder().encode(readableState).write(to: goodURL)
        try Data("{corrupted-sibling".utf8).write(to: badURL)

        let store = GeneralFeedbackDraftStore.shared
        var openedMatWindow: FeedbackMaterialWindow?
        store.openMaterialsWindowHandlerForTesting = { [weak self] matDraft in
            let w = FeedbackMaterialWindow(matDraft)
            FeedbackMaterialWindow.registerRetainedForTesting(w)
            if let nsWin = w.window {
                nsWin.isReleasedWhenClosed = false
                self?.openedWindows.append(nsWin)
            }
            openedMatWindow = w
        }

        var scanDone = false
        store.reconcileRecoveredUnsentMaterialDraftsOnLaunch { scanDone = true }
        XCTAssertTrue(waitUntil(timeout: 5.0) { scanDone && store.recoveredUnsentDrafts.contains(where: { $0.incidentID == incidentID }) })

        // Restore WITH the materials window open (initial spill probe sees 1 readable + 1 damaged sibling).
        XCTAssertTrue(store.restoreRecoveredUnsentDraft(incidentID, openMaterialsWindow: true))
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            openedMatWindow != nil && !store.isLoadingActiveRecoveredDraft && store.notes == "Readable spill notes"
        })
        let matWin = try XCTUnwrap(openedMatWindow)

        // Parent report MUST remain gated with partial-recovery conflict rather than claiming clean restore!
        let initialConflict = try XCTUnwrap(
            store.activeRecoveredDraftConflict,
            "F-02: Open-window probe with 1 readable + 1 damaged sibling must keep parent conflict active"
        )
        XCTAssertEqual(initialConflict.versionCount, 1)
        XCTAssertTrue(initialConflict.hasDamagedSibling)
        XCTAssertTrue(store.isActiveReportIncompleteFromRecovery)
        XCTAssertNotEqual(store.statusKey, "Previous draft restored.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: badURL.path))

        // Retrying while the damaged sibling is STILL unreadable must ALSO preserve the parent recovery gate!
        XCTAssertTrue(FeedbackMaterialWindow.retrySpillRestoreIfOpen(for: incidentID))
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            !matWin.isSpillRestoreInFlightForTesting && store.activeRecoveredDraftConflict?.hasDamagedSibling == true
        })
        XCTAssertTrue(store.isActiveReportIncompleteFromRecovery, "F-02: Retry with remaining damaged sibling must keep parent gate active")
        XCTAssertFalse(matWin.statusTextForTesting.contains("Restored previous draft notes."))

        // Once the damaged sibling is removed and user retries, the conflict clears cleanly!
        try FileManager.default.removeItem(at: badURL)
        let retry2Result = FeedbackMaterialWindow.retrySpillRestoreIfOpenDetailed(for: incidentID)
        XCTAssertEqual(
            retry2Result,
            .started,
            "F-02: retry2 failed: result=\(retry2Result) closed=\(matWin.isClosedForTesting) restoreInFlight=\(matWin.isSpillRestoreInFlightForTesting) saveInFlight=\(matWin.isSpillSaveInFlightForTesting) status=\(matWin.statusTextForTesting)"
        )
        XCTAssertTrue(waitUntil(timeout: 5.0) {
            !matWin.isSpillRestoreInFlightForTesting && store.activeRecoveredDraftConflict == nil && !store.isActiveReportIncompleteFromRecovery
        })
        XCTAssertEqual(store.notes, "Readable spill notes")
    }

    // MARK: - F-03 (P2): Source render canonical lookup runs on independent pool even when image-analysis workers are saturated

    @MainActor
    func testF03_SourceRenderCanonicalLookupSucceedsWhileImageAnalysisWorkersAreSaturated() throws {
        let doc1 = isolation.rootDirectory.appendingPathComponent("f03-img1.md")
        let doc2 = isolation.rootDirectory.appendingPathComponent("f03-img2.md")
        let sourceDoc = isolation.rootDirectory.appendingPathComponent("f03-source.md")
        try "![a](a.png)\n".write(to: doc1, atomically: true, encoding: .utf8)
        try "![b](b.png)\n".write(to: doc2, atomically: true, encoding: .utf8)
        try "# Source View Target\n".write(to: sourceDoc, atomically: true, encoding: .utf8)

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        openedWindows.append(win)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
        win.contentView = webView

        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView

        let releaseAnalysis = DispatchSemaphore(value: 0)
        defer {
            releaseAnalysis.signal()
            releaseAnalysis.signal()
        }
        coord.renderAnalysisProviderForTesting = { url, _, _, _ in
            _ = releaseAnalysis.wait(timeout: .now() + 5.0)
            return MarkdownImageDataCollector.AnalysisResult(
                authorizedResources: [],
                inlinePayload: InlineImagePayload(assets: [:], aliases: [:]),
                unreadableImageCause: nil,
                canonicalBaseDirectory: url.deletingLastPathComponent(),
                prefixAliases: []
            )
        }
        let releaseCanonical = DispatchSemaphore(value: 0)
        let canonicalEnteredLock = NSLock()
        var canonicalEntered = false
        defer { releaseCanonical.signal() }
        coord.canonicalPathResolverForTesting = { url in
            if url.standardizedFileURL == sourceDoc.standardizedFileURL {
                canonicalEnteredLock.lock()
                canonicalEntered = true
                canonicalEnteredLock.unlock()
                _ = releaseCanonical.wait(timeout: .now() + 5.0)
            }
            return url.standardizedFileURL.path
        }

        var renderCount = 0
        var renderedScripts: [String] = []
        coord.renderJavaScriptEvaluatorForTesting = { script, cb in
            renderCount += 1
            renderedScripts.append(script)
            cb(.success(["status": "completed"]))
        }
        var boundDocIDs: [String] = []
        coord.bindReadingIdentityEvaluatorForTesting = { docID, _, _ in
            boundDocIDs.append(docID)
        }
        coord.simulateRendererReadyForTesting()

        // Saturate BOTH preview image-analysis workers (capacity = 2) with doc1 and doc2.
        for doc in [doc1, doc2] {
            coord.render(
                webView: webView, content: "![img](x.png)\n", fileURL: doc,
                viewMode: .preview, appearanceMode: .light, baseFontSize: 16,
                enableMermaid: false, enableKatex: false, enableEmoji: false, enableTypst: false,
                codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
                showLineNumbers: false, showCopyButtons: false
            )
        }
        XCTAssertTrue(
            waitUntil(timeout: 3.0) { coord.activeAnalysisWorkerCountForTesting == 2 },
            "F-03: Both image-analysis worker permits should be saturated"
        )

        // Now render `sourceDoc` in `.source` mode while BOTH unrelated image-analysis workers remain blocked!
        coord.render(
            webView: webView, content: "# Source View Target\n", fileURL: sourceDoc,
            viewMode: .source, appearanceMode: .light, baseFontSize: 16,
            enableMermaid: false, enableKatex: false, enableEmoji: false, enableTypst: false,
            codeHighlightTheme: "default", collapseBlockquotesByDefault: false,
            showLineNumbers: false, showCopyButtons: false
        )

        // Verify Source render mounted immediately AND started the canonical lookup on the independent pool!
        XCTAssertTrue(
            waitUntil(timeout: 3.0) {
                canonicalEnteredLock.lock()
                let started = canonicalEntered
                canonicalEnteredLock.unlock()
                return renderCount >= 1 && started
            },
            "F-03: Source render must mount and start canonical lookup even while image-analysis workers are saturated"
        )
        XCTAssertEqual(coord.activeAnalysisWorkerCountForTesting, 2, "Image-analysis workers remain saturated")

        // Release canonical lookup -> late-binds canonical reading identity on the mounted Source render!
        releaseCanonical.signal()
        let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: sourceDoc.standardizedFileURL.path)
        XCTAssertTrue(
            waitUntil(timeout: 3.0) {
                boundDocIDs.contains(expectedDocID) || renderedScripts.contains(where: { $0.contains(expectedDocID) })
            },
            "F-03: Source render must bind canonical reading identity on independent lookup pool despite saturated image-analysis workers (boundDocIDs=\(boundDocIDs), committedCanonical=\(String(describing: coord.committedDOMCanonicalPathForTesting)), committedGen=\(String(describing: coord.committedDOMGenerationForTesting)), renderCount=\(renderCount))"
        )
        XCTAssertEqual(coord.activeAnalysisWorkerCountForTesting, 2, "Image-analysis workers were still saturated when canonical lookup succeeded")

        releaseAnalysis.signal()
        releaseAnalysis.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { coord.activeAnalysisWorkerCountForTesting == 0 })
    }
}
