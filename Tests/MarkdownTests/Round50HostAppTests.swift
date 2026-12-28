import AppKit
import Foundation
import WebKit
import XCTest

final class Round50HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []
    private var openedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r50-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        resetAllHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        for matWin in openedMaterialWindows {
            if let w = matWin.window {
                w.isReleasedWhenClosed = false
                w.close()
            }
        }
        openedMaterialWindows.removeAll()
        resetAllHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllHooks() {
        PrivateFileWriter.beforeVerifyPublishedBytesHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        MainActor.assumeIsolated {
            FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
            FeedbackMaterialWindow.spillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = nil
            GeneralFeedbackDraftStore.shared.openMaterialsWindowHandlerForTesting = nil
            GeneralFeedbackDraftStore.shared.reset()
            GeneralFeedbackDraftStore.shared.resetRecoveryPersistenceForTesting()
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

    // MARK: - F-01 (P2): Manual HTML, report-copy, and plain-text saves reject external post-publication replacement even when writeAtomicWithExpectation returned a non-nil revision

    @MainActor
    func testF01_ManualHTMLReportAndPlainTextSavesRejectPostPublicationReplacementAfterNonNilRevision() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f01-post-pub", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 0) Direct helper contract: even with a non-nil returnedRevision, replacing or removing the
        // destination before verification MUST fail (return nil), while untouched bytes succeed!
        let helperURL = dir.appendingPathComponent("helper.txt")
        let helperBytes = Data("EXACT-HELPER-BYTES".utf8)
        let helperRev = try XCTUnwrap(
            PrivateFileWriter.writeAtomicWithExpectation(helperBytes, to: helperURL, expectation: .mustNotExist),
            "Precondition: writeAtomicWithExpectation must return a non-nil revision"
        )
        let okRev = PrivateFileWriter.verifyPublishedBytesAndRevision(
            at: helperURL,
            expectedData: helperBytes,
            returnedRevision: helperRev
        )
        XCTAssertEqual(okRev, helperRev)

        PrivateFileWriter.beforeVerifyPublishedBytesHookForTesting = { target in
            guard target.standardizedFileURL == helperURL.standardizedFileURL else { return }
            try? Data("EXTERNAL-OVERWRITE".utf8).write(to: target, options: .atomic)
        }
        XCTAssertNil(
            PrivateFileWriter.verifyPublishedBytesAndRevision(
                at: helperURL,
                expectedData: helperBytes,
                returnedRevision: helperRev
            ),
            "F-01: Helper must reject external replacement even when returnedRevision is non-nil"
        )
        PrivateFileWriter.beforeVerifyPublishedBytesHookForTesting = nil

        // 1) Manual HTML export in MarkdownWebView.Coordinator
        let docURL = dir.appendingPathComponent("source.md")
        try "# Hello".write(to: docURL, atomically: true, encoding: .utf8)
        let htmlDest = dir.appendingPathComponent("manual-export.html")
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        let hostWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        hostWin.isReleasedWhenClosed = false
        openedWindows.append(hostWin)
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: WKWebViewConfiguration())
        hostWin.contentView = webView
        coord.bindForTesting(webView: webView, fileURL: docURL, rendererReady: true)

        var htmlTampered = false
        PrivateFileWriter.beforeVerifyPublishedBytesHookForTesting = { target in
            guard target.standardizedFileURL == htmlDest.standardizedFileURL else { return }
            htmlTampered = true
            try? Data("<html>EXTERNAL-WRITER-HTML</html>".utf8).write(to: target, options: .atomic)
        }
        coord.writeFrozenHTMLSnapshot(
            htmlString: "<html><body>EXPECTED-HTML</body></html>",
            to: htmlDest,
            defaultFilename: "manual-export.html",
            frozenScope: coord.errorRegistry.scope,
            frozenFileURL: docURL,
            frozenSettings: [:],
            frozenUILanguage: "en",
            attemptSequence: 1,
            originWebView: webView
        )
        XCTAssertTrue(waitUntil { htmlTampered && !DestinationPublicationQueue.shared.hasPendingConfirmedWrites })
        XCTAssertTrue(
            waitUntil { webView.subviews.contains(where: { $0 is IncidentNotice }) },
            "F-01: Replaced HTML export after non-nil revision must surface failure notice instead of certifying success"
        )
        XCTAssertEqual(try String(contentsOf: htmlDest, encoding: .utf8), "<html>EXTERNAL-WRITER-HTML</html>")
        PrivateFileWriter.beforeVerifyPublishedBytesHookForTesting = nil

        // 2) Manual report-copy save in GeneralFeedbackDraftStore
        let spillDir = dir.appendingPathComponent("report-spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        GeneralFeedbackDraftStore.failedSaveSpillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        store.includeDiagnostics = false
        store.notes = "REPORT-NOTES-MUST-VERIFY-POST-PUB"
        let reportDest = dir.appendingPathComponent("manual-report.md")

        var reportRemoved = false
        PrivateFileWriter.beforeVerifyPublishedBytesHookForTesting = { target in
            guard target.standardizedFileURL == reportDest.standardizedFileURL else { return }
            reportRemoved = true
            try? FileManager.default.removeItem(at: target)
        }
        var reportOutcome: (Bool, Bool)?
        store.saveReportAsyncDetailed(to: reportDest) { ok, unchanged in
            reportOutcome = (ok, unchanged)
        }
        XCTAssertTrue(waitUntil { reportOutcome != nil && !store.failedReportSaves.isEmpty })
        XCTAssertTrue(reportRemoved)
        XCTAssertEqual(reportOutcome?.0, false, "F-01: Report save must fail when destination vanished after non-nil revision")
        XCTAssertEqual(store.failedReportSaves.count, 1, "F-01: Failed post-publication verification must retain recoverable report")
        PrivateFileWriter.beforeVerifyPublishedBytesHookForTesting = nil

        // 3) Manual plain-text save in FeedbackMaterialWindow
        let incPlain = ErrorIncident(kind: .renderer, source: .app, stage: "r50-f01-plain")
        let draftPlain = IncidentDraft(incPlain)
        draftPlain.includeDiagnostics = false
        draftPlain.materialContext = FeedbackMaterialContext(
            document: nil,
            sample: "PLAIN-TEXT-EXPECTED-BODY",
            originalURL: nil,
            provenance: "captured",
            mode: "sample"
        )
        let matWin = FeedbackMaterialWindow(draftPlain)
        openedMaterialWindows.append(matWin)
        FeedbackMaterialWindow.registerRetainedForTesting(matWin)
        if let w = matWin.window {
            w.isReleasedWhenClosed = false
            openedWindows.append(w)
        }
        XCTAssertTrue(waitUntil { matWin.hasCompletedInitialSpillProbeForTesting })

        let plainDest = dir.appendingPathComponent("manual-plain.md")
        matWin.savePlainTextDestinationProviderForTesting = { plainDest }
        var plainTampered = false
        PrivateFileWriter.beforeVerifyPublishedBytesHookForTesting = { target in
            guard target.standardizedFileURL == plainDest.standardizedFileURL else { return }
            plainTampered = true
            try? Data("EXTERNAL-PLAIN-REPLACEMENT".utf8).write(to: target, options: .atomic)
        }
        var plainOK: Bool?
        matWin.savePlainTextDraftForTesting { plainOK = $0 }
        XCTAssertTrue(waitUntil { plainOK != nil })
        XCTAssertTrue(plainTampered)
        XCTAssertEqual(plainOK, false, "F-01: Plain-text material save must fail when destination changed after non-nil revision")
        PrivateFileWriter.beforeVerifyPublishedBytesHookForTesting = nil

        // Positive control: untouched plain-text save succeeds cleanly with expected bytes!
        let cleanPlainDest = dir.appendingPathComponent("clean-plain.md")
        matWin.savePlainTextDestinationProviderForTesting = { cleanPlainDest }
        var cleanOK: Bool?
        matWin.savePlainTextDraftForTesting { cleanOK = $0 }
        XCTAssertTrue(waitUntil { cleanOK != nil })
        XCTAssertEqual(cleanOK, true)
        XCTAssertEqual(try String(contentsOf: cleanPlainDest, encoding: .utf8), "PLAIN-TEXT-EXPECTED-BODY")
    }
}
