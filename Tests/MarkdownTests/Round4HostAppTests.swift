import AppKit
import SwiftUI
import WebKit
import XCTest

private final class R4HostAttachmentProtocol: URLProtocol {
    static let lock = NSLock()
    static var events: [String] = []
    static var postCount = 0
    static var deleteCount = 0
    static var uploadGate: DispatchSemaphore?
    static var uploadEntered: XCTestExpectation?
    static var uploadedReceipt: FeedbackAttachmentReceipt?

    static func reset() {
        lock.lock()
        events = []
        postCount = 0
        deleteCount = 0
        uploadGate = nil
        uploadEntered = nil
        uploadedReceipt = nil
        lock.unlock()
    }

    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self.events.append("\(method) \(path)")
        if method == "POST" { Self.postCount += 1 }
        if method == "DELETE" { Self.deleteCount += 1 }
        let gate = Self.uploadGate
        let entered = Self.uploadEntered
        let receipt = Self.uploadedReceipt
        Self.lock.unlock()

        if method == "POST" {
            let url = request.url!
            let uploadBody: Data = {
                if let direct = request.httpBody { return direct }
                guard let stream = request.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    data.append(buf, count: n)
                }
                return data
            }()
            DispatchQueue.global(qos: .userInitiated).async {
                entered?.fulfill()
                if let gate {
                    _ = gate.wait(timeout: .now() + 5)
                }
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let r = receipt ?? FeedbackAttachmentReceipt(
                    id: String(repeating: "1", count: 64),
                    url: nil,
                    size: uploadBody.count,
                    sha256: FeedbackAttachmentClient.digest(uploadBody),
                    delete_token: String(repeating: "2", count: 64),
                    expires_at: Int(Date().addingTimeInterval(86400).timeIntervalSince1970),
                    visibility: "private"
                )
                let body = (try? JSONEncoder().encode(r)) ?? Data()
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!
                self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        }

        let status = (method == "DELETE") ? 204 : 404
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

final class Round4HostAppTests: XCTestCase {
    private var iso: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Full isolation guard prevents ErrorFeedback.capture and preference saves from touching
        // real user preferences or live attachment directories (B9-05).
        iso = try TestEnvironmentIsolationGuard(label: "r4-host")
    }

    override func tearDownWithError() throws {
        ErrorFeedback.supplementProvider = nil
        IncidentNotice.copyReportWriter = nil
        R4HostAttachmentProtocol.reset()
        iso?.tearDown()
        iso = nil
        try super.tearDownWithError()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("r4-host-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeIsolatedClient() -> FeedbackAttachmentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R4HostAttachmentProtocol.self]
        return FeedbackAttachmentClient(configuration: config)
    }

    // MARK: - H01: Description edit preserves resource digests & stops when on-disk resource bytes change


    // MARK: - H02: Explicit diagnostics opt-out in materials window survives newer review-panel notes


    // MARK: - H03: Delete completing during suspended verification prevents restaging & upload


    // MARK: - H05: Stale My Feedback row Delete passes expectedKey and never deletes a replacement job


    // MARK: - H08: Materials handoff during upload queues atomically & supplement callback preserves materialChanged


    // MARK: - H09: Pasting a smaller sample after failed document replacement works & keeps previous doc restorable


    // MARK: - H10: Inline Save fallback evaluates latest draft.report lazily & refreshes selectable text


    // MARK: - H11, H12, H13, H16: Export gate, read-generation reload retirement, monitor revision separation & access-failure dedup

    func testH11ExportGateRejectsDeferredRenderAfterPDFExport() {
        XCTAssertFalse(RenderExecutionPolicy.canExportCommittedRender(
            isWebViewLoaded: true,
            renderingPositionContent: false,
            hasPendingRenderRequest: false,
            requestedNativeGeneration: 3,
            lastCommittedNativeGeneration: 3,
            isFileReadInFlight: false,
            hasPendingReloadWhileReading: false,
            hasDeferredRenderAfterPDFExport: true
        ))
    }

    func testH12OlderDiskReloadDoesNotRetireNewerFailedReloadNotice() {
        let olderRetired = RenderExecutionPolicy.retiredNoticeKindsOnRenderCommit(
            isDiskReload: true,
            readGeneration: 1,
            latestReadGeneration: 2
        )
        XCTAssertFalse(olderRetired.contains(.reload), "Older reload A (gen 1) must NOT retire newer failed reload B (gen 2)'s notice")

        let latestRetired = RenderExecutionPolicy.retiredNoticeKindsOnRenderCommit(
            isDiskReload: true,
            readGeneration: 2,
            latestReadGeneration: 2
        )
        XCTAssertTrue(latestRetired.contains(.reload), "Latest successful disk reload must retire .reload notice")
    }

    func testH13HostFileMonitorKeepsObservedRevisionSeparateFromDisplayedRevision() throws {
        let dir = try makeTempDir("h13-monitor-rev")
        let file = dir.appendingPathComponent("note.md")
        try Data("# V2 on disk\n".utf8).write(to: file)
        let revB = try XCTUnwrap(BoundedFileReader.revision(at: file))

        let monitor = HostFileMonitor(
            revisionProvider: { _ in revB },
            openDescriptor: { _ in -1 },
            closeDescriptor: { _ in }
        )
        let started = expectation(description: "monitor started")
        var observedInitial: BoundedFileReader.FileRevisionSnapshot?
        monitor.start(
            url: file,
            pollingInterval: 60,
            isStillActive: { true },
            onInitialRevision: { rev in
                observedInitial = rev
                started.fulfill()
            },
            onPollRevision: { _ in },
            onWriteEvent: {},
            onRenameOrDelete: {}
        )
        wait(for: [started], timeout: 3)
        monitor.stop()

        XCTAssertEqual(observedInitial, revB)
        XCTAssertEqual(monitor.lastObservedDiskRevision, revB)
        XCTAssertNil(monitor.lastKnownRevision, "Initial stat B must NOT be marked already displayed before an actual read confirms it")
    }

    func testH16AccessFailureTrackerDeduplicatesRepeatedDeniedOpensAndRecoversOnSuccess() throws {
        let dir = try makeTempDir("h16-tracker")
        let file = dir.appendingPathComponent("a.md")
        try Data("# A".utf8).write(to: file)
        var tracker = HostAccessFailureTracker()
        let rev = try XCTUnwrap(BoundedFileReader.revision(at: file))
        let eacces = NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))

        let first = tracker.shouldPresentNotice(path: file.path, error: eacces, statRevision: rev, force: false)
        XCTAssertTrue(first.shouldPresent)
        tracker.markDismissed(for: first.fingerprint)

        // Subsequent 2s poll hits same denied open -> suppressed (does NOT remount dismissed notice!).
        let second = tracker.shouldPresentNotice(path: file.path, error: eacces, statRevision: rev, force: false)
        XCTAssertFalse(second.shouldPresent)

        // Manual retry (`force: true`) presents again.
        let forced = tracker.shouldPresentNotice(path: file.path, error: eacces, statRevision: rev, force: true)
        XCTAssertTrue(forced.shouldPresent)

        // After permissions are restored and read succeeds, reset clears state cleanly.
        tracker.reset()
        XCTAssertNil(tracker.activeFailure)
    }

    // MARK: - H14: CLIExporter unified arbiter prevents timeout from exiting before commit or leaving staging

    func testH14CLIExporterUnifiedArbiterBlocksTimeoutDuringCommitAndCleansStagingBeforeExit() throws {
        let dir = try makeTempDir("h14-cli-arbiter")
        let input = dir.appendingPathComponent("in.md")
        let output = dir.appendingPathComponent("out.pdf")
        let staging1 = dir.appendingPathComponent(".flux-pdf-1.pdf")
        try Data("# Hi".utf8).write(to: input)
        try Data("pdf-bytes".utf8).write(to: staging1)

        // Case 1: Timeout wins BEFORE commit -> staging MUST already be deleted when exitHandler runs!
        var stagingExistedAtExit: Bool?
        var capturedExitCode: Int32?
        let exp1 = CLIExporter(rawInputURL: input, outputURL: output, exitHandler: { code in
            capturedExitCode = code
            stagingExistedAtExit = FileManager.default.fileExists(atPath: staging1.path)
        })
        let arbiter1 = PDFPublicationArbiter()
        exp1.attachPrintArbiterForTesting(arbiter1) {
            if arbiter1.tryCancelBeforeCommit() || arbiter1.isCancelled {
                try? FileManager.default.removeItem(at: staging1)
            }
        }
        exp1.triggerTimeoutForTesting()
        XCTAssertEqual(capturedExitCode, 1)
        XCTAssertEqual(stagingExistedAtExit, false, "Timeout MUST finish staging cleanup BEFORE invoking exitHandler")
        XCTAssertTrue(arbiter1.isCancelled)

        // Case 2: Runner already claimed `.committing` -> timeout MUST yield (zero premature exit(1))!
        var exitCalledDuringCommit = false
        let exp2 = CLIExporter(rawInputURL: input, outputURL: output, exitHandler: { _ in
            exitCalledDuringCommit = true
        })
        let arbiter2 = PDFPublicationArbiter()
        XCTAssertTrue(arbiter2.tryBeginCommit())
        exp2.attachPrintArbiterForTesting(arbiter2) {}
        exp2.triggerTimeoutForTesting()
        XCTAssertFalse(exitCalledDuringCommit, "Timeout must yield once shared arbiter has entered .committing")
    }

    // MARK: - H15: Failed routine preference saves surface persistent inline incident & retry without relaunch

    func testH15RoutinePreferenceWriteFailureSurfacesInlineIncidentAndClearsOnRetry() throws {
        let dir = try makeTempDir("h15-pref-save")
        let plist = dir.appendingPathComponent("prefs.plist")
        let store = SharedPreferenceStore(fileURL: plist)
        let suite = "com.fluxmarkdown.test.r4.h15.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let pref = AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false, reportSaveFailures: true)
        pref.applyLocalLanguage = { _ in }
        pref.syncDebounceInterval = 0.02

        // Make parent dir read-only so debounced save & flush fail while keeping dirty values in memory.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

        pref.baseFontSize = 20
        let incidentDeadline = Date().addingTimeInterval(3.0)
        while pref.lastSaveFailureIncident == nil && Date() < incidentDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertNotNil(pref.lastSaveFailureIncident, "Failed routine save must surface persistent inline incident")
        XCTAssertEqual(pref.lastSaveFailureIncident?.stage, "preference-save")
        XCTAssertEqual(pref.baseFontSize, 20, "Dirty value must be retained for retry")

        // Restore write permissions and retry without relaunching -> commits & clears incident!
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        XCTAssertTrue(pref.retrySaveSharedPreferences())
        XCTAssertNil(pref.lastSaveFailureIncident, "Successful retry must clear inline save-failure incident")

        let reader = SharedPreferenceStore(fileURL: plist)
        XCTAssertEqual(reader.double(forKey: "baseFontSize"), 20)
    }

    // MARK: - H18: QuickLookRegistration.diagnosticSummary classifies timeout & launch-failed distinctly

    func testH18QuickLookDiagnosticSummaryPreservesTimeoutAndLaunchFailedThroughSanitization() throws {
        let dir = try makeTempDir("h18-sig-diag")
        let fakeApp = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeApp, withIntermediateDirectories: true)

        for (code, expected) in [(Int32(-15), "timeout"), (Int32(-1), "launch-failed"), (Int32(1), "invalid"), (Int32(0), "valid")] {
            let summary = QuickLookRegistration.diagnosticSummary(
                appURL: fakeApp,
                runner: { exec, _ in
                    if exec.hasSuffix("codesign") {
                        return RegistrationCommandResult(status: code, output: "")
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                },
                orderProvider: { [] },
                editorProvider: { _ in nil },
                defaultsStore: iso.defaults
            )
            XCTAssertTrue(summary.contains("- signature: \(expected)"), "Expected '- signature: \(expected)' in:\n\(summary)")
            let sanitized = IncidentQuickLookCheck.sanitize(["signature": expected])
            XCTAssertEqual(sanitized["signature"], expected, "Sanitizer must allow signature=\(expected)")
        }

        // Distinct guidance for signature-launch vs signature-timeout.
        let launchIncident = ErrorIncident(kind: .quickLook, source: .app, stage: "signature-launch")
        let timeoutIncident = ErrorIncident(kind: .quickLook, source: .app, stage: "signature-timeout")
        XCTAssertNotEqual(launchIncident.guidance, timeoutIncident.guidance)
        XCTAssertTrue(launchIncident.guidance.contains("Could not start"))
    }

    // MARK: - H19: Secondary feedback views use displayTitle & typed usage-enable/usage-disable guidance

    func testH19PreferenceIncidentsRetainMeaningInNotesReportsAndReopenedViews() {
        let prefIncident = ErrorIncident(kind: .relaunch, source: .app, stage: "preference-save")
        let prefDraft = IncidentDraft(prefIncident)
        prefDraft.prepareDefaultContent()
        XCTAssertTrue(prefDraft.notes.contains("Preference could not be saved"), "Default note must use displayTitle, not relaunch title")
        XCTAssertTrue(prefDraft.report.contains("Observed result: Preference could not be saved"))

        let enableInc = ErrorIncident(kind: .usageSettings, source: .app, stage: "usage-enable")
        let disableInc = ErrorIncident(kind: .usageSettings, source: .app, stage: "usage-disable")
        XCTAssertTrue(enableInc.isValid)
        XCTAssertTrue(disableInc.isValid)
        XCTAssertTrue(enableInc.guidance.contains("turning usage statistics on"))
        XCTAssertTrue(disableInc.guidance.contains("turning usage statistics off"))
    }

    // MARK: - H21: Superseded reading-history failure after async classification does not present modal

    func testH21SupersededReadingHistoryFailureDoesNotPresentRecoveryAfterClassification() throws {
        let dir = try makeTempDir("h21-nav")
        let doc1 = dir.appendingPathComponent("1.md")
        let doc2 = dir.appendingPathComponent("2.md")
        let doc3 = dir.appendingPathComponent("3.md")
        try Data("# 1".utf8).write(to: doc1)
        try Data("# 2".utf8).write(to: doc2)
        try Data("# 3".utf8).write(to: doc3)

        let suite = "com.fluxmarkdown.test.r4.h21.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ReadingJourneyStore(defaults: defaults)
        var presentedCount = 0
        store.presentFailureForTesting = { _, _ in presentedCount += 1 }
        store.followedLink(from: doc1, state: .initial, to: doc2)

        final class FailingOpener: DocumentOpening {
            var onFailFired: (() -> Void)?
            func openDocument(withContentsOf url: URL, display displayDocument: Bool, completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
                completionHandler(nil, false, CocoaError(.fileReadNoSuchFile))
                onFailFired?()
            }
            func openDocument(_ sender: Any?) {}
        }
        let opener = FailingOpener()
        // Immediately after openDocument invokes its failure callback (which kicks off async classification),
        // jump to doc3 so the navigation token advances before classification completes!
        opener.onFailFired = {
            store.followedLink(from: doc2, state: .initial, to: doc3)
        }
        store.navigate(-1, from: doc2, state: .initial, controller: opener)

        let waitDone = expectation(description: "async classification settles")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { waitDone.fulfill() }
        wait(for: [waitDone], timeout: 2)
        XCTAssertEqual(presentedCount, 0, "Superseded reading-history failure must not present recovery over newer document")
    }

    // MARK: - H22 & H17-38: Malformed --export-pdf invocations carry mode and print safe CLI diagnostic report

    func testH22MalformedExportPDFPrintsValidationStageAndFeedbackURL() {
        let missingArgs = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf"])
        if case .invalid(let msg, let mode) = missingArgs {
            XCTAssertEqual(mode, "--export-pdf")
            let output = CLIErrorGuidance.formatInvalidInvocation(message: msg, mode: mode)
            let lines = output.split(separator: "\n").map(String.init)
            XCTAssertTrue(output.contains("Error: \(msg)"))
            XCTAssertEqual(
                lines.first(where: { $0.hasPrefix("Stage: ") }),
                "Stage: validate-arguments",
                "CLI invalid-invocation header line must explicitly report validate-arguments"
            )
            XCTAssertTrue(
                lines.dropFirst(2).contains("Stage: validate-input"),
                "Nested diagnostic summary must retain incident stage validate-input"
            )
            XCTAssertTrue(output.contains("https://github.com/xykong/flux-markdown/issues/new"))
        } else {
            XCTFail("Expected .invalid for bare --export-pdf")
        }

        let emptyInput = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", ""])
        if case .invalid(_, let mode) = emptyInput {
            XCTAssertEqual(mode, "--export-pdf")
        } else {
            XCTFail("Expected .invalid for empty input path")
        }

        let conflicting = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "--repair-quicklook"])
        if case .invalid(_, let mode) = conflicting {
            XCTAssertEqual(mode, "--export-pdf")
        } else {
            XCTFail("Expected .invalid for conflicting mode flag")
        }
    }

    // MARK: - H23: Copy Link clears matching failure status on successful retry or dismiss


    // MARK: - H24: Native image recovery & disclosure accessibility values localized in all 6 host tables

    func testH24ImageFolderAndDisclosureAccessibilityLocalizedInAllSixHostCatalogs() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        let requiredKeys = [
            "Choose Image Folder…",
            "Could not start the system code-signature check. Try repairing Quick Look again.",
            "collapsed",
            "expanded",
        ]
        for lang in locales {
            let path = repoRoot.appendingPathComponent("Sources/Markdown/\(lang).lproj/Localizable.strings")
            let data = try Data(contentsOf: path)
            let dict = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
            for key in requiredKeys {
                let value = try XCTUnwrap(dict[key], "Missing key '\(key)' in Sources/Markdown/\(lang).lproj/Localizable.strings")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if lang != "en" {
                    XCTAssertNotEqual(value, key, "Non-English locale '\(lang)' should translate '\(key)'")
                }
            }
        }
    }

    // MARK: - H25: Feedback URL stays within 6000-byte limit for a single 1,100-combining-mark grapheme

    func testH25FeedbackURLRespects6000ByteCapForSingleLongCombiningGrapheme() {
        let incident = ErrorIncident(kind: .general, source: .app)
        let monsterGrapheme = "a" + String(repeating: "\u{0301}", count: 1100)
        let url = incident.feedbackURL(includeDiagnostics: false, notes: monsterGrapheme)
        XCTAssertLessThanOrEqual(url.absoluteString.utf8.count, 6000, "URL must stay within 6000 UTF-8 bytes even for 1100 combining marks")
        let body = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        XCTAssertTrue(body.contains("Incident: \(incident.id.uuidString)"), "Fixed Incident header must be preserved")
    }

    // MARK: - Helpers

    private func findButton(in root: NSView, titled title: String) -> NSButton? {
        if let btn = root as? NSButton, btn.title == title { return btn }
        for sub in root.subviews {
            if let found = findButton(in: sub, titled: title) { return found }
        }
        return nil
    }

    private func findTextView(in root: NSView) -> NSTextView? {
        if let tv = root as? NSTextView { return tv }
        for sub in root.subviews {
            if let found = findTextView(in: sub) { return found }
        }
        return nil
    }
}
