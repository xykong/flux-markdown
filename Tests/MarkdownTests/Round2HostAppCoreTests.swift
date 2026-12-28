import AppKit
import XCTest

final class Round2HostAppCoreTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r2-host")
    }

    override func tearDown() {
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    // MARK: - S1-01 & S1-31: CLI launch-arg prefix filtering, `--` preservation, unknown long flags & --register-only

    func testCLIRouterPreservesLaunchFlagNamedOperandsAfterDoubleDashAndRejectsUnknownLongFlags() {
        // S1-01: `-psn_final.pdf` after `--` MUST NOT be stripped as a LaunchServices flag!
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "--", "notes.md", "-psn_final.pdf"]),
            .exportPDF(inputPath: "notes.md", outputPath: "-psn_final.pdf")
        )
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "--", "-AppleLanguages", "out.pdf"]),
            .exportPDF(inputPath: "-AppleLanguages", outputPath: "out.pdf")
        )
        // Leading LaunchServices flags before the mode flag are still stripped cleanly.
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "-psn_0_12345", "-AppleLanguages", "(en)", "--export-pdf", "a.md", "b.pdf"]),
            .exportPDF(inputPath: "a.md", outputPath: "b.pdf")
        )

        // S1-31: Unknown long flags reject with .invalid instead of silently launching GUI.
        if case .invalid = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pfd", "a.md"]) {
            // Expected
        } else {
            XCTFail("Unknown long option --export-pfd must not launch GUI")
        }
        // S1-31: --register-only is in knownModes and rejected as unescaped filename.
        if case .invalid = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "a.md", "--register-only"]) {
            // Expected
        } else {
            XCTFail("--register-only must be treated as a reserved mode flag unless escaped with --")
        }
        // Ordinary GUI file arguments still launch GUI.
        XCTAssertEqual(CLIArgumentRouter.parse(["FluxMarkdown", "/tmp/notes.md"]), .gui)
        XCTAssertEqual(CLIArgumentRouter.parse(["FluxMarkdown", "--", "--weird-file.md"]), .gui)
    }

    // MARK: - S1-08: Rapid double Back does not overwrite intermediate Forward position

    func testReadingJourneyRapidDoubleBackPreservesIntermediateForwardPosition() throws {
        let suite = "R2JourneyS108.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-rj-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let doc = dir.appendingPathComponent("guide.md")
        try "# A\n# B\n# C\n".write(to: doc, atomically: true, encoding: .utf8)

        let snapA = ReadingSnapshot(id: "a", hash: "", index: 0, top: 0, scrollY: 0, zoom: 1)
        let snapB = ReadingSnapshot(id: "b", hash: "", index: 1, top: 0, scrollY: 400, zoom: 1)
        let snapC = ReadingSnapshot(id: "c", hash: "", index: 2, top: 0, scrollY: 900, zoom: 1)

        final class QueueController: DocumentOpening {
            var completions: [((NSDocument?, Bool, (any Error)?) -> Void)] = []
            var onOpen: (() -> Void)?
            func openDocument(_ sender: Any?) {}
            func openDocument(withContentsOf url: URL, display displayDocument: Bool, completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
                completions.append(completionHandler)
                onOpen?()
            }
        }

        let store = ReadingJourneyStore(defaults: defaults)
        store.jump(in: doc, from: snapA, to: snapB)
        store.jump(in: doc, from: snapB, to: snapC)
        XCTAssertEqual(store.history.map(\.state), [snapA, snapB, snapC])

        let controller = QueueController()
        // Press Back twice rapidly from still-visible C before async open completes.
        store.navigate(-1, from: doc, state: snapC, controller: controller)
        store.navigate(-1, from: doc, state: snapC, controller: controller)

        // Intermediate entry B MUST stay intact (not overwritten with C!).
        XCTAssertEqual(store.history[1].state, snapB, "Rapid second Back must not clobber intermediate Forward entry B")
        XCTAssertEqual(store.history[2].state, snapC)
    }

    // MARK: - S1-16 & S1-17: CLI timeout covers slow path I/O & single arbiter prevents timeout+commit race

    func testCLITimeoutFiresDuringSlowPathResolution() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-cli-to-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("slow.md")
        let output = dir.appendingPathComponent("slow.pdf")

        let exited = expectation(description: "CLI exporter timed out")
        var exitCode: Int32 = 0
        let sem = DispatchSemaphore(value: 0)
        let exporter = CLIExporter(rawInputURL: input, outputURL: output, timeoutSeconds: 0.15) { code in
            exitCode = code
            exited.fulfill()
        }
        exporter.beforePathResolutionHook = {
            _ = sem.wait(timeout: .now() + 2)
        }
        exporter.run()
        wait(for: [exited], timeout: 2)
        sem.signal()
        XCTAssertEqual(exitCode, 1)
    }

    func testPDFPublicationArbiterEnforcesExclusiveCommitVsCancelOwnership() {
        // Case 1: Cancel wins before commit -> commit forbidden.
        let arbiter1 = PDFPublicationArbiter()
        XCTAssertTrue(arbiter1.tryCancelBeforeCommit())
        XCTAssertFalse(arbiter1.tryBeginCommit())
        XCTAssertEqual(arbiter1.state, .cancelled)

        // Case 2: Commit wins before cancel -> cancel forbidden; actual commit outcome reported.
        let arbiter2 = PDFPublicationArbiter()
        XCTAssertTrue(arbiter2.tryBeginCommit())
        XCTAssertFalse(arbiter2.tryCancelBeforeCommit())
        XCTAssertTrue(arbiter2.finishCommit(succeeded: true))
        XCTAssertEqual(arbiter2.state, .completed(true))
    }

    // MARK: - S1-19: QuickLookRegistration.run bounds pipe drain even with silent inherited grandchild

    func testQuickLookRegistrationRunBoundsInheritedSilentStdoutHolderByTimeout() {
        let start = CFAbsoluteTimeGetCurrent()
        // Child spawns a background grandchild that inherits stdout and sleeps 5s, while child exits immediately!
        let result = QuickLookRegistration.run("/bin/sh", ["-c", "(sleep 5 >/dev/null 2>&1 &) ; (sleep 5 &) ; exit 0"], timeout: 0.35)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(result.status, -15, "Inherited open stdout writer must hit command timeout instead of hanging")
        XCTAssertLessThan(elapsed, 2.0)
    }

    // MARK: - S1-20: QuickLook probe requires per-run nonce & rejects pre-start markers

    func testQuickLookProbeEvidenceRequiresPerRunNonceAndRejectsEarlierRun() throws {
        let sharedToken = UUID().uuidString
        let nonceA = UUID().uuidString
        let nonceB = UUID().uuidString
        let executable = URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview")

        let fileA = URL(fileURLWithPath: "/tmp/\(QuickLookProbeEvidence.filename(token: sharedToken, nonce: nonceA))")
        let infoA = try XCTUnwrap(QuickLookProbeEvidence.probeInfo(for: fileA))
        XCTAssertEqual(infoA.token, sharedToken)
        XCTAssertEqual(infoA.nonce, nonceA)

        let now = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let jsonA = String(decoding: try JSONSerialization.data(withJSONObject: [[
            "eventMessage": QuickLookProbeEvidence.marker(token: sharedToken, version: "1.66.1000", build: "1000", stage: "rendered", nonce: nonceA),
            "subsystem": "com.markdownquicklook.app",
            "processImagePath": executable.path,
            "timestamp": iso.string(from: now.addingTimeInterval(0.5))
        ]]), as: UTF8.self)

        // Overlapping run B with the same probeToken but different nonce MUST NOT accept run A's marker!
        XCTAssertTrue(QuickLookProbeEvidence.rendered(in: jsonA, token: sharedToken, version: "1.66.1000", build: "1000", executableURL: executable, notBefore: now, nonce: nonceA))
        XCTAssertFalse(QuickLookProbeEvidence.rendered(in: jsonA, token: sharedToken, version: "1.66.1000", build: "1000", executableURL: executable, notBefore: now, nonce: nonceB))

        // Marker 0.5s before startup must be rejected (no 1-second retroactive tolerance).
        let jsonBeforeStart = String(decoding: try JSONSerialization.data(withJSONObject: [[
            "eventMessage": QuickLookProbeEvidence.marker(token: sharedToken, version: "1.66.1000", build: "1000", stage: "rendered", nonce: nonceA),
            "subsystem": "com.markdownquicklook.app",
            "processImagePath": executable.path,
            "timestamp": iso.string(from: now.addingTimeInterval(-0.5))
        ]]), as: UTF8.self)
        XCTAssertFalse(QuickLookProbeEvidence.rendered(in: jsonBeforeStart, token: sharedToken, version: "1.66.1000", build: "1000", executableURL: executable, notBefore: now, nonce: nonceA))
    }

    // MARK: - S1-24: QuickLook repair carries failure details & directs invalid bundle to download

    func testQuickLookRepairFailurePresentationDistinguishesMissingBundleFromTransientCommandFailure() {
        var missingResult = QuickLookRepairResult()
        missingResult.errors = ["invalid-app-or-editor-state"]
        var openedDownload: URL?
        let missingPres = QuickLookRepairController.failurePresentation(for: missingResult, retry: {}, openDownload: { url in
            openedDownload = url
            return true
        })
        XCTAssertEqual(missingPres.recoveryTitle, "Download Latest Version")
        XCTAssertEqual(missingPres.incident.reason, .resourceUnavailable)
        XCTAssertFalse(missingPres.incident.codes.isEmpty)
        missingPres.recovery()
        XCTAssertEqual(openedDownload, QuickLookRepairController.downloadURL)

        var cmdResult = QuickLookRepairResult()
        cmdResult.errors = ["extension-add:9"]
        var retried = false
        let cmdPres = QuickLookRepairController.failurePresentation(for: cmdResult, retry: { retried = true })
        XCTAssertEqual(cmdPres.recoveryTitle, "Try Again")
        XCTAssertEqual(cmdPres.incident.reason, .operationFailed)
        XCTAssertEqual(cmdPres.incident.codes.first?.code, 9)
        cmdPres.recovery()
        XCTAssertTrue(retried)
    }

    // MARK: - S1-25: UpdateErrorUserDriver second Copy Download Link retries pasteboard with single ack

    func testUpdateErrorFallbackSecondCopyButtonActuallyRetriesPasteboardAndAcksOnce() {
        var copyAttempts = 0
        var alertPresentations = 0
        var acks = 0
        let driver = UpdateErrorUserDriver(
            presentRecovery: { _ in .alertFirstButtonReturn },
            presentAlert: { _ in
                alertPresentations += 1
                return .alertFirstButtonReturn
            },
            openURL: { _ in false },
            reportIncident: { _ in },
            copyToPasteboard: { _ in
                copyAttempts += 1
                return copyAttempts >= 2 // First fails, second succeeds!
            }
        )
        driver.showUpdaterError(NSError(domain: "SUSparkleErrorDomain", code: 4005)) {
            acks += 1
        }
        XCTAssertEqual(alertPresentations, 2)
        XCTAssertEqual(copyAttempts, 2, "Second Copy Download Link click must actually retry copying")
        XCTAssertEqual(acks, 1)
    }

    // MARK: - S1-28: Bare editor-style line link with query string routes locally

    func testLinkNavigationSupportsQueryStringOnBareEditorLineLink() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-ln-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let origin = dir.appendingPathComponent("index.md")
        let target = dir.appendingPathComponent("notes2.md")
        try "# Notes".write(to: target, atomically: true, encoding: .utf8)

        guard case .localLink(let bare) = LinkNavigation.routeHref("notes2.md:12?view=plain", relativeTo: origin) else {
            return XCTFail("Bare notes2.md:12?view=plain must route as local editor line link")
        }
        guard case .localLink(let dotted) = LinkNavigation.routeHref("./notes2.md:12?view=plain", relativeTo: origin) else {
            return XCTFail("./notes2.md:12?view=plain must route as local editor line link")
        }
        XCTAssertEqual(bare.url.standardizedFileURL, dotted.url.standardizedFileURL)
        XCTAssertEqual(bare.line, 12)
        XCTAssertEqual(dotted.line, 12)
    }

    // MARK: - S1-29: External language change updates LocalizationManager without writing back

    func testExternalLanguageChangeUpdatesLocalizationManagerWithoutWriteBack() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-lang-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plist = dir.appendingPathComponent("shared.plist")
        let suite = "R2Lang.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let previousActive = LocalizationManager.activeLanguage
        defer { LocalizationManager.apply(languageCode: previousActive ?? "system") }

        let writer = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        writer.set("en", forKey: "uiLanguage")
        XCTAssertTrue(writer.synchronize())

        let pref = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: plist, alwaysReload: false),
            localStore: defaults,
            migrateFromAppGroup: false
        )
        var appliedLanguages: [String] = []
        pref.applyObservedLanguage = { lang in
            appliedLanguages.append(lang)
        }

        // External instance switches language to French.
        writer.set("fr", forKey: "uiLanguage")
        XCTAssertTrue(writer.synchronize())
        let revBefore = BoundedFileReader.revision(at: plist)

        pref.observePreferenceChanges()
        XCTAssertEqual(appliedLanguages, ["fr"])
        XCTAssertEqual(BoundedFileReader.revision(at: plist), revBefore, "Observing external language change must not write back to shared plist")

        // Invalid external language falls back to "system".
        writer.set("invalid-lang", forKey: "uiLanguage")
        XCTAssertTrue(writer.synchronize())
        pref.observePreferenceChanges()
        XCTAssertEqual(appliedLanguages, ["fr", "system"])
    }

    // MARK: - S1-30: Inline Copy Link failure stays mounted and reveals selectable text

    func testAttachCopyLinkFailureStaysMountedAndRevealsSelectableTextWhenPasteboardRejects() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 300))
        let incident = ErrorIncident(kind: .link, source: .app)
        IncidentNotice.attachCopyLinkFailure(to: host, incident: incident, text: "https://example.org/doc", writer: { _ in false })

        let notice = host.subviews.compactMap { $0 as? IncidentNotice }.first
        XCTAssertNotNil(notice)
        func findButton(in view: NSView, title: String) -> NSButton? {
            if let b = view as? NSButton, b.title == title { return b }
            for s in view.subviews { if let hit = findButton(in: s, title: title) { return hit } }
            return nil
        }
        func findSelectableText(in view: NSView, containing text: String) -> NSTextField? {
            if let f = view as? NSTextField, f.isSelectable, f.stringValue.contains(text) { return f }
            for s in view.subviews { if let hit = findSelectableText(in: s, containing: text) { return hit } }
            return nil
        }

        let copyBtn = findButton(in: notice!, title: ErrorFeedback.text("Copy Link"))
        XCTAssertNotNil(copyBtn)
        copyBtn?.performClick(nil)

        XCTAssertNotNil(notice?.superview, "Copy Link failure notice must stay mounted when pasteboard write fails")
        XCTAssertNotNil(findSelectableText(in: notice!, containing: "https://example.org/doc"))
    }
}
