import AppKit
import Foundation
import UserNotifications
import WebKit
import XCTest

/// Regression suite for Round 6 Codex Host App, UI & CLI findings
/// (H6-01..H6-03, H6-05, H6-08..H6-14, H6-18..H6-20, H6-22..H6-25).
final class Round6HostAppTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var savedAttachmentJobsDir: URL?
    private var savedAttachmentStagingDir: URL?
    private var savedErrorPrefProvider: (() -> AppearancePreference)!
    private var savedLanguageProvider: (() -> String)!
    private var isolatedDefaultsNames: [String] = []

    override func setUp() {
        super.setUp()
        savedAttachmentJobsDir = FeedbackAttachmentJob.directoryOverride
        savedAttachmentStagingDir = IncidentDraft.attachmentDirectoryOverride
        savedErrorPrefProvider = ErrorFeedback.preferenceProvider
        savedLanguageProvider = DiagnosticEnvironment.defaultLanguageProvider

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r6-host-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        tempDirs.append(root)
        FeedbackAttachmentJob.directoryOverride = root.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = root.appendingPathComponent("staging", isDirectory: true)

        let pref = makeIsolatedPreference(in: root)
        ErrorFeedback.preferenceProvider = { pref }
        DiagnosticEnvironment.defaultLanguageProvider = { pref.uiLanguage }
    }

    override func tearDown() {
        FeedbackAttachmentJob.directoryOverride = savedAttachmentJobsDir
        IncidentDraft.attachmentDirectoryOverride = savedAttachmentStagingDir
        ErrorFeedback.preferenceProvider = savedErrorPrefProvider
        DiagnosticEnvironment.defaultLanguageProvider = savedLanguageProvider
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
        let suiteName = "com.fluxmarkdown.test.r6host.\(UUID().uuidString)"
        isolatedDefaultsNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = SharedPreferenceStore(
            fileURL: root.appendingPathComponent("shared-prefs-\(UUID().uuidString).plist")
        )
        return AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false, history: nil, reportSaveFailures: false)
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r6h-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "com.fluxmarkdown.test.r6host.ud.\(UUID().uuidString)"
        isolatedDefaultsNames.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func spinMainRunLoop(until predicate: () -> Bool, timeout: TimeInterval = 5.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: - H6-01 (P0): Relative & absolute symlink/.. CLI path resolution never overwrites wrong directory

    func testH6_01_CLIPathResolutionFollowsSymlinkBeforeDotDotForInputExplicitAndDefaultOutput() throws {
        let root = try makeTempDir("cli-symlink-dotdot")
        let fm = FileManager.default
        let oneDir = root.appendingPathComponent("one", isDirectory: true)
        let twoDir = root.appendingPathComponent("two", isDirectory: true)
        let twoSubDir = twoDir.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: oneDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: twoSubDir, withIntermediateDirectories: true)

        // one/link -> two/sub
        let linkURL = oneDir.appendingPathComponent("link")
        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: twoSubDir.path)

        let oneMD = oneDir.appendingPathComponent("source.md")
        let twoMD = twoDir.appendingPathComponent("source.md")
        let onePDF = oneDir.appendingPathComponent("source.pdf")
        let twoPDF = twoDir.appendingPathComponent("source.pdf")
        try "MD ONE".write(to: oneMD, atomically: true, encoding: .utf8)
        try "MD TWO".write(to: twoMD, atomically: true, encoding: .utf8)
        try "fixture one".write(to: onePDF, atomically: true, encoding: .utf8)
        try "fixture two".write(to: twoPDF, atomically: true, encoding: .utf8)

        let realTwoMD = try DocumentOpenSupport.resolveRawPathForOpening(twoMD.path).get()
        let realTwoPDF = realTwoMD.deletingPathExtension().appendingPathExtension("pdf")
        let realTwoNewPDF = realTwoMD.deletingLastPathComponent().appendingPathComponent("brand-new.pdf")

        // 1. Relative input with symlink/.. resolves to two/source.md, NOT one/source.md!
        let relInput = try DocumentOpenSupport.resolveRawPathForOpening("one/link/../source.md", relativeTo: root.path).get()
        XCTAssertEqual(relInput.path, realTwoMD.path)
        XCTAssertEqual(try String(contentsOf: relInput, encoding: .utf8), "MD TWO")

        // 2. Default output derived from relative symlink/.. input resolves to two/source.pdf, NOT one/source.pdf!
        let defaultOut = try CLIExporter.resolveOutputDestination(
            rawOutputPath: nil,
            resolvedInputURL: relInput,
            currentDirectory: root.path
        ).get()
        XCTAssertEqual(defaultOut.path, realTwoPDF.path)

        // 3. Explicit relative output `one/link/../source.pdf` resolves to two/source.pdf (existing target)!
        let explicitRelExisting = try CLIExporter.resolveOutputDestination(
            rawOutputPath: "one/link/../source.pdf",
            resolvedInputURL: realTwoMD,
            currentDirectory: root.path
        ).get()
        XCTAssertEqual(explicitRelExisting.path, realTwoPDF.path)

        // Simulate atomic replacement on resolved destination and verify one/source.pdf is UNTOUCHED!
        let staging = root.appendingPathComponent("staging.pdf")
        try "NEW PDF PAYLOAD".write(to: staging, atomically: true, encoding: .utf8)
        _ = try fm.replaceItemAt(explicitRelExisting, withItemAt: staging)
        XCTAssertEqual(try String(contentsOf: twoPDF, encoding: .utf8), "NEW PDF PAYLOAD")
        XCTAssertEqual(try String(contentsOf: onePDF, encoding: .utf8), "fixture one", "Unrelated one/source.pdf must NEVER be overwritten!")

        // 4. Explicit relative non-existent target `one/link/../brand-new.pdf` resolves into two/!
        let explicitRelNew = try CLIExporter.resolveOutputDestination(
            rawOutputPath: "one/link/../brand-new.pdf",
            resolvedInputURL: realTwoMD,
            currentDirectory: root.path
        ).get()
        XCTAssertEqual(explicitRelNew.path, realTwoNewPDF.path)

        // 5. Absolute path with symlink/.. resolves identically to two/brand-new.pdf!
        let absRaw = root.path + "/one/link/../brand-new.pdf"
        let explicitAbsNew = try CLIExporter.resolveOutputDestination(
            rawOutputPath: absRaw,
            resolvedInputURL: realTwoMD,
            currentDirectory: root.path
        ).get()
        XCTAssertEqual(explicitAbsNew.path, realTwoNewPDF.path)

        // 6. Output aliasing input through symlink/.. is rejected by validateOutputDestination!
        let collisionTarget = try CLIExporter.resolveOutputDestination(
            rawOutputPath: "one/link/../source.md",
            resolvedInputURL: realTwoMD,
            currentDirectory: root.path
        ).get()
        XCTAssertEqual(
            CLIExporter.validateOutputDestination(rawInputURL: twoMD, resolvedInputURL: realTwoMD, outputURL: collisionTarget),
            .outputEqualsInput
        )
    }

    // MARK: - H6-02 & H6-03 (P1): Live Quick Look order merge, conditional editor preservation & full rollback

    func testH6_02_QuickLookRepairPreservesConcurrentOrderAndEditorEditsAndSkipsRestoreOnSignatureFailure() throws {
        let dir = try makeTempDir("ql-h602")
        let fakeApp = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        // Scenario A: User edits displayOrder [A,B] -> [B,C,A] and editor E1 -> E2 during pluginkit.
        var liveOrder: [String] = ["com.example.A", "com.example.B"]
        var liveFlag: Bool? = false
        var liveEditor = "com.example.E1"
        var restoredCalls: [[String: String]] = []

        let res = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: nil,
            captureEditors: { ["net.daringfireball.markdown": liveEditor] },
            currentEditorProvider: { _ in liveEditor },
            orderSnapshotProvider: {
                QuickLookRegistration.OrderPreferencesSnapshot(
                    displayOrder: .valid(liveOrder),
                    userHasOrdered: liveFlag.map { .valid($0) } ?? .absent
                )
            },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(fakeExt.path)\n")
                }
                if exec == "/usr/bin/pluginkit" && args.contains("-a") {
                    // Simulate concurrent user edits during pluginkit!
                    liveOrder = ["com.example.B", "com.example.C", "com.example.A"]
                    liveEditor = "com.example.E2"
                } else if exec == "/usr/bin/defaults" && args.count >= 4 && args[0] == "write" && args[2] == "displayOrder" {
                    liveOrder = Array(args.dropFirst(4))
                } else if exec == "/usr/bin/defaults" && args.count >= 5 && args[0] == "write" && args[2] == "userHasOrdered" {
                    liveFlag = (args[4] == "true")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { map in
                restoredCalls.append(map)
                return []
            }
        )
        XCTAssertTrue(res.succeeded)
        XCTAssertEqual(liveOrder, [QuickLookRegistration.identifier, "com.example.B", "com.example.C", "com.example.A"], "Concurrent order entry C must be preserved")
        XCTAssertEqual(liveEditor, "com.example.E2", "Concurrent editor switch to E2 must NOT be reverted to E1")
        XCTAssertTrue(restoredCalls.isEmpty, "Auto-preserve must not overwrite E2 when lsregister did not hijack to FluxMarkdown")

        // Scenario B: Signature check fails BEFORE lsregister -> GUI auto-preserve MUST NOT restore editors!
        var sigFailRestored = false
        let sigFail = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: nil,
            captureEditors: { ["net.daringfireball.markdown": "com.example.E1"] },
            currentEditorProvider: { _ in "com.example.E2" },
            orderSnapshotProvider: { .init(displayOrder: .absent, userHasOrdered: .absent) },
            runner: { exec, _ in
                if exec == "/usr/bin/codesign" { return RegistrationCommandResult(status: 1, output: "invalid signature") }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in
                sigFailRestored = true
                return []
            }
        )
        XCTAssertFalse(sigFail.succeeded)
        XCTAssertFalse(sigFailRestored, "Pre-registration signature failure must NOT write back auto-captured editors")
    }

    func testH6_03_QuickLookPreferenceTimeoutsAndRollbackFailuresAreHandledCompletely() throws {
        let dir = try makeTempDir("ql-h603")
        let fakeApp = dir.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        // Case 1: Step 1 (displayOrder) lands on disk, THEN times out (-15) -> must roll back displayOrder to [A, B]!
        let enabledOut = "+    \(QuickLookRegistration.identifier)(1.0)\t\(fakeExt.path)\n"
        var order1: QuickLookRegistration.SavedOrderState = .valid(["A", "B"])
        var flag1: QuickLookRegistration.SavedBoolState = .valid(false)
        let r1 = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: [:],
            orderSnapshotProvider: { .init(displayOrder: order1, userHasOrdered: flag1) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOut)
                }
                if exec == "/usr/bin/defaults" && args[0] == "write" && args[2] == "displayOrder" {
                    let values = Array(args.dropFirst(4))
                    order1 = .valid(values)
                    if values.first == QuickLookRegistration.identifier {
                        return RegistrationCommandResult(status: -15, output: "timed out after write")
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertFalse(r1.succeeded)
        XCTAssertEqual(order1, .valid(["A", "B"]), "Timed-out displayOrder write that landed on disk must be rolled back")
        XCTAssertEqual(flag1, .valid(false))

        // Case 2: Step 2 (userHasOrdered) lands on disk, THEN times out (-15) -> BOTH keys must roll back!
        var order2: QuickLookRegistration.SavedOrderState = .valid(["A", "B"])
        var flag2: QuickLookRegistration.SavedBoolState = .valid(false)
        let r2 = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: [:],
            orderSnapshotProvider: { .init(displayOrder: order2, userHasOrdered: flag2) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOut)
                }
                if exec == "/usr/bin/defaults" && args[0] == "write" && args[2] == "displayOrder" {
                    order2 = .valid(Array(args.dropFirst(4)))
                    return RegistrationCommandResult(status: 0, output: "")
                }
                if exec == "/usr/bin/defaults" && args[0] == "write" && args[2] == "userHasOrdered" {
                    let val = (args[4] == "true")
                    flag2 = .valid(val)
                    if val {
                        return RegistrationCommandResult(status: -15, output: "timed out after write")
                    }
                    return RegistrationCommandResult(status: 0, output: "")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertFalse(r2.succeeded)
        XCTAssertEqual(order2, .valid(["A", "B"]), "displayOrder must roll back when userHasOrdered times out")
        XCTAssertEqual(flag2, .valid(false), "userHasOrdered must ALSO roll back when its write landed before timing out")

        // Case 3: Step 2 fails AND rollback fails -> result reports dedicated preview-order-rollback stage!
        var order3: QuickLookRegistration.SavedOrderState = .valid(["A", "B"])
        let flag3: QuickLookRegistration.SavedBoolState = .valid(false)
        let r3 = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: [:],
            orderSnapshotProvider: { .init(displayOrder: order3, userHasOrdered: flag3) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: enabledOut)
                }
                if exec == "/usr/bin/defaults" && args[0] == "write" && args[2] == "displayOrder" {
                    let vals = Array(args.dropFirst(4))
                    if vals.first == QuickLookRegistration.identifier {
                        order3 = .valid(vals)
                        return RegistrationCommandResult(status: 0, output: "")
                    }
                    // Rollback write fails!
                    return RegistrationCommandResult(status: 2, output: "rollback denied")
                }
                if exec == "/usr/bin/defaults" && args[0] == "write" && args[2] == "userHasOrdered" {
                    return RegistrationCommandResult(status: 1, output: "write failed")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] }
        )
        XCTAssertFalse(r3.succeeded)
        XCTAssertTrue(r3.errors.contains("preview-order-rollback:2"), "Rollback failure must be recorded explicitly: \(r3.errors)")
        XCTAssertEqual(r3.failureStage, "preview-order-rollback")
    }

    // MARK: - H6-05 (P1): FeedbackMaterialWindow disables actions & invalidates stale ZIP during async document switch

    func testH6_05_MaterialWindowBlocksHandoffAndInvalidatesStaleZIPDuringAsyncDocumentReplacement() throws {
        let dir = try makeTempDir("material-race")
        let docA = dir.appendingPathComponent("A.md")
        let docB = dir.appendingPathComponent("B.md")
        try "document A".write(to: docA, atomically: true, encoding: .utf8)
        try "document B".write(to: docB, atomically: true, encoding: .utf8)

        let draft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        draft.materialContext = .captured(document: "document A", url: docA, first: nil, last: nil)
        let window = FeedbackMaterialWindow(draft)
        var handedOff: [IncidentDraft] = []
        window.reportHandler = { handedOff.append($0) }

        // First prepare a valid ZIP for A.
        let pkgA = try FeedbackReproduction.prepare(
            source: "document A",
            mode: "document",
            diagnostics: "",
            incident: draft.incident.id,
            originalURL: docA,
            resources: []
        )
        let zipURL = dir.appendingPathComponent("demo.zip")
        var zipDone = false
        window.writePackageAsync(to: zipURL, package: pkgA) { _ in zipDone = true }
        spinMainRunLoop(until: { zipDone })
        XCTAssertEqual(window.packageURL, zipURL)
        XCTAssertTrue(window.isShowZIPEnabledForTesting)

        // Start async replacement with B while holding B's background reader open.
        let readerEntered = DispatchSemaphore(value: 0)
        let releaseReader = DispatchSemaphore(value: 0)
        window.documentReaderForTesting = { url in
            readerEntered.signal()
            _ = releaseReader.wait(timeout: .now() + 5)
            return try FeedbackReproduction.document(url)
        }
        window.beginChooseDocumentForTesting(docB)
        XCTAssertEqual(readerEntered.wait(timeout: .now() + 2), .success)

        // While B is loading: Save, Open Feedback Page, and Show ZIP MUST all be disabled and packageURL cleared!
        XCTAssertTrue(window.isChoosingDocumentForTesting)
        XCTAssertFalse(window.isSaveEnabledForTesting)
        XCTAssertFalse(window.isOpenPageEnabledForTesting)
        XCTAssertFalse(window.isShowZIPEnabledForTesting)
        XCTAssertNil(window.packageURL, "Starting replacement with B must immediately invalidate A's packageURL")

        // Attempting openPage while choosing B must NOT hand off stale document A!
        window.openPage()
        XCTAssertTrue(handedOff.isEmpty, "openPage must not hand off stale document A while B is loading")

        // Attempting writePackageAsync while choosing B must reject with CancellationError!
        var lateWriteRejected = false
        window.writePackageAsync(to: zipURL, package: pkgA) { result in
            if case .failure = result { lateWriteRejected = true }
        }
        XCTAssertTrue(lateWriteRejected)

        // Release B read -> B commits with packageURL STILL nil (never showing A's demo.zip)!
        releaseReader.signal()
        spinMainRunLoop(until: { !window.isChoosingDocumentForTesting })
        XCTAssertNil(window.packageURL)
        XCTAssertFalse(window.isShowZIPEnabledForTesting)
        window.openPage()
        XCTAssertEqual(handedOff.count, 1)
        XCTAssertEqual(handedOff.first?.materialContext?.document, "document B")
        window.close()
    }

private final class R6BlockedGitHubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let resp = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("[]".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

    // MARK: - H6-08 / H6-09 / H6-19 / H6-20 / H6-24: Follow-up controller durability, concurrency & notifications

    @MainActor
    func testH6_08_H6_09_H6_19_H6_20_H6_24_FeedbackFollowUpControllerHardening() async throws {
        let dir = try makeTempDir("followup-ctrl")
        let file = dir.appendingPathComponent("feedback-follow-up.json")
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        // Inject an offline mock session so persistence tests never hit api.github.com (B9-41).
        let mockConfig = URLSessionConfiguration.ephemeral
        mockConfig.protocolClasses = [R6BlockedGitHubProtocol.self]
        let mockSession = URLSession(configuration: mockConfig)
        defer { mockSession.invalidateAndCancel() }

        // Seed history with incident X.
        let incidentX = ErrorIncident(kind: .renderer, source: .app)
        let cInit = FeedbackFollowUpController(file: file, session: mockSession, defaults: defaultsA, attachmentJobsProvider: { [] })
        cInit.register(incidentX)
        await cInit.waitForPersistenceForTesting()
        XCTAssertEqual(cInit.state.reports.count, 1)

        // H6-08: Deny directory permission -> new controller MUST mark historyUnavailable=true and NOT overwrite X!
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        let cOutage = FeedbackFollowUpController(file: file, session: mockSession, defaults: defaultsB, attachmentJobsProvider: { [] })
        XCTAssertTrue(cOutage.historyUnavailable, "EACCES on directory must mark historyUnavailable=true, not empty state")
        XCTAssertTrue(cOutage.state.reports.isEmpty)

        // Restore permissions, register incident A during outage, retryLoadHistoryAndMerge -> BOTH X and A survive!
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let incidentA = ErrorIncident(kind: .math, source: .app)
        cOutage.register(incidentA)
        await cOutage.waitForPersistenceForTesting()
        XCTAssertTrue(cOutage.hasUnsavedSessionChanges)
        XCTAssertTrue(cOutage.retryLoadHistoryAndMerge())
        XCTAssertFalse(cOutage.historyUnavailable)
        XCTAssertFalse(cOutage.hasUnsavedSessionChanges)
        XCTAssertEqual(Set(cOutage.state.reports.map(\.incident)), Set([incidentX.id, incidentA.id]))

        // H6-09: Two concurrent instances both loaded {X, A}; Left adds B, Right adds C -> BOTH B and C survive!
        let left = FeedbackFollowUpController(file: file, session: mockSession, defaults: makeIsolatedDefaults(), attachmentJobsProvider: { [] })
        let right = FeedbackFollowUpController(file: file, session: mockSession, defaults: makeIsolatedDefaults(), attachmentJobsProvider: { [] })
        let incidentB = ErrorIncident(kind: .mermaid, source: .app)
        let incidentC = ErrorIncident(kind: .typst, source: .app)
        left.register(incidentB)
        await left.waitForPersistenceForTesting()
        right.register(incidentC)
        await right.waitForPersistenceForTesting()
        let reloaded = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: file))
        XCTAssertEqual(Set(reloaded.reports.map(\.incident)), Set([incidentX.id, incidentA.id, incidentB.id, incidentC.id]))

        // H6-09 (untrack + refresh order): Left untracks incidentC, Right still had incidentC in memory and saves incidentD -> C stays deleted!
        left.untrack(incidentC.id)
        await left.waitForPersistenceForTesting()
        let incidentD = ErrorIncident(kind: .vega, source: .app)
        right.register(incidentD)
        await right.waitForPersistenceForTesting()
        let afterUntrack = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: file))
        XCTAssertFalse(afterUntrack.reports.contains(where: { $0.incident == incidentC.id }), "Untracked incidentC must NOT be resurrected by peer instance")
        XCTAssertTrue(afterUntrack.reports.contains(where: { $0.incident == incidentD.id }))

        // H6-19: Untracking final report while unwritable -> retrySave() succeeds even when list is empty & followRepliesEnabled=false!
        let singleFile = dir.appendingPathComponent("single.json")
        let cSingle = FeedbackFollowUpController(file: singleFile, session: mockSession, defaults: makeIsolatedDefaults(), attachmentJobsProvider: { [] })
        let only = ErrorIncident(kind: .renderer, source: .app)
        cSingle.register(only)
        await cSingle.waitForPersistenceForTesting()
        cSingle.enable(false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        cSingle.untrack(only.id)
        await cSingle.waitForPersistenceForTesting()
        XCTAssertTrue(cSingle.hasUnsavedSessionChanges)
        XCTAssertTrue(cSingle.state.reports.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        XCTAssertTrue(cSingle.retrySave(), "retrySave must persist empty list even when automatic checking is disabled")
        XCTAssertFalse(cSingle.hasUnsavedSessionChanges)
        let singleReloaded = try XCTUnwrap(try FeedbackFollowUpState.loadIfPresent(from: singleFile))
        XCTAssertTrue(singleReloaded.reports.isEmpty)

        // H6-20: Notification click target ID matches notified dedup ID (both point to newest unread reply 7:2)!
        let notifFile = dir.appendingPathComponent("notif.json")
        let notifDefaults = makeIsolatedDefaults()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var nState = FeedbackFollowUpState()
        let nID = UUID()
        nState.register(incident: nID, date: baseDate)
        try nState.associate(incident: nID, candidates: [
            FeedbackIssue(number: 7, title: "Issue 7", body: "", author: "reporter", createdAt: baseDate)
        ], manual: true)
        nState.merge(number: 7, replies: [
            FeedbackReply(id: 1, author: "maintainer", body: "First reply", createdAt: baseDate.addingTimeInterval(10)),
            FeedbackReply(id: 2, author: "maintainer", body: "Second reply", createdAt: baseDate.addingTimeInterval(20)),
        ])
        try nState.save(to: notifFile)

        let cNotif = FeedbackFollowUpController(file: notifFile, session: mockSession, defaults: notifDefaults, attachmentJobsProvider: { [] })
        var postedRequests: [UNNotificationRequest] = []
        cNotif.notificationAdder = { req, done in
            postedRequests.append(req)
            done(nil)
        }
        cNotif.notifyNewReplies()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(postedRequests.count, 1)
        let clickedReplyID = postedRequests[0].content.userInfo["reply"] as? String
        let dedupLog = notifDefaults.stringArray(forKey: "feedback.notifiedReplies") ?? []
        XCTAssertEqual(clickedReplyID, "7:2", "Notification userInfo target must match newest unread reply")
        XCTAssertEqual(dedupLog, ["7:2"], "Notified dedup log must record the exact same reply ID as userInfo")

        // H6-24: Deleting stale attachment job A when job B exists on disk does NOT report "Local attachment draft discarded."!
        let incAtt = ErrorIncident(kind: .renderer, source: .app)
        let draftA = IncidentDraft(incAtt)
        draftA.materialContext = .captured(document: "Attachment A", url: nil, first: nil, last: nil)
        draftA.includeDocument = true
        let zipA = try draftA.prepareDocumentAttachment()
        let jobA = try FeedbackAttachmentJob.prepare(draftA, zip: zipA, expectedZipSHA256: draftA.attachmentZipSHA256)

        // Replace job A on disk with job B (different key) under same incident ID.
        try FileManager.default.removeItem(at: jobA.folder)
        let draftB = IncidentDraft(incAtt)
        draftB.materialContext = .captured(document: "Attachment B", url: nil, first: nil, last: nil)
        draftB.includeDocument = true
        let zipB = try draftB.prepareDocumentAttachment()
        let jobB = try FeedbackAttachmentJob.prepare(draftB, zip: zipB, expectedZipSHA256: draftB.attachmentZipSHA256)
        XCTAssertNotEqual(jobA.key, jobB.key)

        let cAtt = FeedbackFollowUpController(file: dir.appendingPathComponent("att.json"), session: mockSession, defaults: makeIsolatedDefaults())
        cAtt.deleteAttachmentJob(jobA)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(cAtt.status, ErrorFeedback.text("Attachment changed since review. Review the updated attachment before deleting."))
        XCTAssertEqual(try FeedbackAttachmentJob.loadMetadataIfPresent(incAtt.id)?.key, jobB.key)
        for ctrl in [cInit, cOutage, left, right, cSingle, cNotif, cAtt] {
            ctrl.enable(false)
            await ctrl.waitForPersistenceForTesting()
        }
    }

    // MARK: - H6-12: Missing-value launch flags return invalid instead of swallowing CLI mode

    func testH6_12_MissingValueLaunchFlagsFailClosedInsteadOfSwallowingCLIMode() {
        let badInvocations: [[String]] = [
            ["FluxMarkdown", "-AppleLanguages", "--register-only", "--repair-quicklook"],
            ["FluxMarkdown", "-AppleLanguages", "--export-pdf", "note.md"],
            ["FluxMarkdown", "-AppleLanguages"],
            ["FluxMarkdown", "-NSDocumentRevisionsDebugMode", "--", "note.md"],
            ["FluxMarkdown", "-NSConstraintBasedLayoutVisualizeMutuallyExclusiveConstraints", "--repair-quicklook"],
        ]
        for args in badInvocations {
            if case .invalid = CLIArgumentRouter.parse(args) {
                // Expected exit 2 usage error
            } else {
                XCTFail("Expected .invalid for missing-value launch flag invocation \(args), got \(CLIArgumentRouter.parse(args))")
            }
        }
        // Positive control: launch flag with valid value still routes cleanly.
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "-AppleLanguages", "(de)", "--export-pdf", "note.md"]),
            .exportPDF(inputPath: "note.md", outputPath: nil)
        )
    }

    // MARK: - H6-13 / B7-35: Headless/CLI in-process localization bootstrap uses isolated defaults and never mutates AppleLanguages

    func testH6_13_InProcessLocalizationBootstrapDoesNotMutateAppleLanguages() throws {
        let key = "AppleLanguages"
        let suiteName = "flux.r6.h6-13.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        isolatedDefaultsNames.append(suiteName)
        let sentinel = ["fr"]
        isolatedDefaults.set(sentinel, forKey: key)

        LocalizationManager.resetForTesting(defaults: isolatedDefaults)
        defer {
            LocalizationManager.resetForTesting(defaults: .standard)
        }

        LocalizationManager.bootstrapInProcess(initialPreference: "system")
        XCTAssertEqual(isolatedDefaults.persistentDomain(forName: suiteName)?[key] as? [String], sentinel,
                       "bootstrapInProcess(system) must NEVER remove AppleLanguages")

        LocalizationManager.bootstrapInProcess(initialPreference: "de")
        XCTAssertEqual(isolatedDefaults.persistentDomain(forName: suiteName)?[key] as? [String], sentinel,
                       "bootstrapInProcess(de) must NEVER overwrite AppleLanguages")

        // Positive control: GUI bootstrap DOES write to the injected defaults store (never UserDefaults.standard).
        LocalizationManager.resetForTesting(defaults: isolatedDefaults)
        LocalizationManager.bootstrap(initialPreference: "de")
        XCTAssertEqual(isolatedDefaults.persistentDomain(forName: suiteName)?[key] as? [String], ["de"])
    }

    // MARK: - H6-14: Quick Look repair & self-test CLI failures emit actionable guidance & prefilled feedback URL

    func testH6_14_QuickLookCLIFailuresProvideGuidanceAndPrefilledFeedbackURL() {
        let sigTimeout = QuickLookRepairResult(errors: ["signature:-15"])
        let timeoutMsg = CLIErrorGuidance.formatQuickLookRepairFailure(result: sigTimeout)
        XCTAssertTrue(timeoutMsg.contains("Stage: signature-timeout"))
        XCTAssertTrue(timeoutMsg.contains("https://github.com/xykong/flux-markdown/issues/new?"))
        XCTAssertFalse(timeoutMsg.contains("Reinstall FluxMarkdown"), "Inconclusive signature timeout must not claim bundle corruption")

        let sigInvalid = QuickLookRepairResult(errors: ["signature:1"])
        let invalidMsg = CLIErrorGuidance.formatQuickLookRepairFailure(result: sigInvalid)
        XCTAssertTrue(invalidMsg.contains("Stage: signature-invalid"))
        XCTAssertTrue(invalidMsg.contains("Reinstall FluxMarkdown"))

        let rollbackFail = QuickLookRepairResult(errors: ["preview-order:1", "preview-order-rollback:2"])
        let rbMsg = CLIErrorGuidance.formatQuickLookRepairFailure(result: rollbackFail)
        XCTAssertTrue(rbMsg.contains("Stage: preview-order-rollback"))
        XCTAssertTrue(rbMsg.contains("https://github.com/xykong/flux-markdown/issues/new?"))

        let selfTestMsg = CLIErrorGuidance.formatQuickLookSelfTestUnconfirmed()
        XCTAssertTrue(selfTestMsg.contains("Stage: self-test-unconfirmed"))
        XCTAssertTrue(selfTestMsg.contains("https://github.com/xykong/flux-markdown/issues/new?"))
        XCTAssertFalse(selfTestMsg.contains("Reinstall"), "Unconfirmed self-test must not blame bundle corruption")
    }

    // MARK: - H6-22: Closing a multi-tab/full-screen window discards its unconsumed deferred search placement

    func testH6_22_ClosingNonMovableWindowDiscardsStaleDeferredSearchPlacement() throws {
        let dir = try makeTempDir("placement")
        let docURL = dir.appendingPathComponent("note.md")
        try "# Note".write(to: docURL, atomically: true, encoding: .utf8)

        let store = DocumentWindowPlacementStore()
        let placement = try XCTUnwrap(SearchWindowPlacement(frame: CGRect(x: 100, y: 100, width: 480, height: 340), displayID: 1))
        let screen = SearchWindowPlacement.Screen(id: 1, visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        store.set(placement, for: docURL)

        let tabbedWin = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        // Multi-tab window defers placement without consuming it.
        let deferred = WindowAccessor.applyPendingSearchPlacement(
            to: tabbedWin,
            for: docURL,
            store: store,
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in true },
            screensProvider: { [screen] }
        )
        XCTAssertNil(deferred)
        XCTAssertNotNil(store.peekID(for: docURL), "Placement stays queued while window remains open")

        // Closing that non-movable window discards its exact pending request ID.
        WindowAccessor.clearDeferredSearchPlacement(for: tabbedWin)
        XCTAssertNil(store.peekID(for: docURL), "Closing window must discard unconsumed deferred search placement")

        // Subsequent normal standalone window must NOT receive the stale 480x340 frame!
        let laterWin = NSWindow(contentRect: CGRect(x: 20, y: 20, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        let laterFrame = WindowAccessor.applyPendingSearchPlacement(
            to: laterWin,
            for: docURL,
            store: store,
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in false },
            screensProvider: { [screen] }
        )
        XCTAssertNil(laterFrame)
    }

    // MARK: - H6-23: StarReminderSession releases visible card on Source switch & renderer loss

    func testH6_23_StarReminderDismissesVisibleCardOnSourceSwitchAndRendererLoss() throws {
        let defaults = makeIsolatedDefaults()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        // Seed eligible state (firstSeen 15 days ago, 5 reading days).
        var state = StarReminderState(firstSeen: start)
        for day in 0..<5 {
            state.recordReading(at: start.addingTimeInterval(Double(day) * 86_400))
        }
        defaults.set(try JSONEncoder().encode(state), forKey: StarReminderStore.key)
        let store = StarReminderStore(defaults: defaults, now: start)

        let eligibleAt = start.addingTimeInterval(15 * 86_400)
        let session = StarReminderSession(store: store)
        let webView = WKWebView(frame: .zero)
        let docURL = URL(fileURLWithPath: "/tmp/star.md")

        session.attach(webView, url: docURL, preview: true)
        XCTAssertTrue(store.claim(session.id, now: eligibleAt))
        XCTAssertEqual(store.owner, session.id)
        let shownBefore = store.state.displayCount

        // Switching to Source mode releases visible card ownership without altering displayCount.
        session.attach(webView, url: docURL, preview: false)
        XCTAssertNil(store.owner, "Switching to Source mode must dismiss visible Star invitation card")
        XCTAssertEqual(store.state.displayCount, shownBefore)

        // Renderer loss also releases visible card ownership.
        let session2 = StarReminderSession(store: store)
        session2.attach(webView, url: docURL, preview: true)
        let laterDay = eligibleAt.addingTimeInterval(40 * 86_400)
        store.recordReading(seconds: 35, now: laterDay)
        XCTAssertTrue(store.claim(session2.id, now: laterDay))
        XCTAssertEqual(store.owner, session2.id)
        session2.pauseForRendererLoss()
        XCTAssertNil(store.owner, "Renderer loss must dismiss visible Star invitation card")
        session.invalidate()
        session2.invalidate()
    }

    // MARK: - H6-11 & H6-25: TSV pre-open failure stays unpinned & UTF-8 exact comparison catches NFC->NFD

    func testH6_11_H6_25_TSVPreOpenAccessFailureStaysUnpinnedAndNFCvsNFDTriggersReRender() throws {
        let dir = try makeTempDir("tsv-eacces")
        let tsv = dir.appendingPathComponent("table.tsv")
        try "a\tb\n1\t2\n".write(to: tsv, atomically: true, encoding: .utf8)
        let rev = try XCTUnwrap(BoundedFileReader.revision(at: tsv))
        // H6-11: Pre-open EACCES leaves capturedReadRevision == nil -> must NOT pin lastFailedFileRevision!
        let decision = HostReloadPolicy.afterFailedRead(
            capturedReadRevision: nil,
            postFailureRevision: rev,
            pendingReloadWhileReading: false,
            internalRetryCount: 0
        )
        XCTAssertNil(decision.pinnedFailedRevision, "Pre-open EACCES must not pin failed revision so permission restore auto-reloads")

        // H6-25: NFC é vs NFD e\u{0301} are equal under Swift ==, distinct under UTF-8 bytes!
        let nfc = "\u{00E9}"
        let nfd = "e\u{0301}"
        XCTAssertEqual(nfc, nfd)
        XCTAssertFalse(nfc.utf8.elementsEqual(nfd.utf8))
        XCTAssertFalse(
            RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
                forceFullRender: false,
                isPreviewMode: true,
                wasPreviewMode: true,
                renderingPositionContent: false,
                contentUnchanged: nfc.utf8.elementsEqual(nfd.utf8),
                fileURLUnchanged: true,
                truncatedUnchanged: true,
                featuresUnchanged: true,
                presentationUnchanged: true
            )
        )
    }
}
