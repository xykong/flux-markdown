import AppKit
import Darwin
import Foundation
import SwiftUI
import UserNotifications
import WebKit
import XCTest

private final class R21MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, URL?, [String: String], Data))?
    private let stateLock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let req = request
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (status, overrideURL, headers, body) = try handler(req)
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                let response = HTTPURLResponse(
                    url: overrideURL ?? req.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: body)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.stateLock.lock()
                let stopped = self.isStopped
                self.stateLock.unlock()
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.lock()
        isStopped = true
        stateLock.unlock()
    }
}

/// Regression tests for ALL 18 Round 21 Host App & CLI findings (`H21-01..H21-18`).
final class Round21HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var priorLedgerEnv: String?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "round21-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        priorLedgerEnv = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        unsetenv("FLUX_QL_CHANGE_LEDGER")
        R21MockURLProtocol.handler = nil
        resetAllStaticHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        resetAllStaticHooks()
        R21MockURLProtocol.handler = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        if let priorLedgerEnv {
            setenv("FLUX_QL_CHANGE_LEDGER", priorLedgerEnv, 1)
        } else {
            unsetenv("FLUX_QL_CHANGE_LEDGER")
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllStaticHooks() {
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
        FeedbackMaterialWindow.spillDirectoryForTesting = nil
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = nil
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = nil
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = nil
        FeedbackMaterialWindow.zipInputLimitForTesting = nil
        FeedbackMaterialWindow.resourceBudgetProbeTimeoutForTesting = nil
        FeedbackMaterialWindow.spillFileReaderForTesting = nil
        FeedbackMaterialWindow.spillFileWriterForTesting = nil
        FeedbackMaterialWindow.spillFileRemoverForTesting = nil
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        FeedbackMaterialWindow.resourceBudgetProbeForTesting = nil
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = nil
        FeedbackMaterialWindow.oversizedCloseAlertPresenterForTesting = nil
        FeedbackMaterialWindow.confirmSpillRestoreConflictForTesting = nil
        FeedbackMaterialWindow.chooseSpillRestoreVersionForTesting = nil
        FeedbackMaterialWindow.reviewPackageAlertPresenterForTesting = nil
        FeedbackMaterialWindow.choosePlainTextSlotForTesting = nil
        FeedbackMaterialWindow.presentPlainTextChooserAlertForTesting = nil
        FeedbackMaterialWindow.accessibilityNotificationObserverForTesting = nil
        QuickLookRegistration.lockAcquireTimeoutForTesting = nil
        ErrorFeedback.alertPresenterForTesting = nil
        ErrorFeedback.defaultOpenURLForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationNeedsMaterialSpillFlushOverrideForTesting = nil
        AppDelegate.terminationMaterialSpillFlusherForTesting = nil
        AppDelegate.terminationFlushTimeoutForTesting = nil
        AppDelegate.terminationFailureDeciderForTesting = nil
        AppDelegate.terminationFailureDeciderDetailedForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [R21MockURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    @MainActor
    private func makeFollowUpController(
        session: URLSession? = nil,
        fileName: String = "follow-up.json",
        openURL: @escaping (URL) -> Bool = { _ in true },
        now: @escaping () -> Date = Date.init
    ) -> FeedbackFollowUpController {
        let fileURL = isolation.rootDirectory.appendingPathComponent(fileName)
        let suiteName = "com.xykong.Markdown.r21.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: "feedback.followReplies")
        return FeedbackFollowUpController(
            file: fileURL,
            session: session ?? makeMockSession(),
            openURL: openURL,
            now: now,
            defaults: defaults,
            sharedPreference: nil
        )
    }

    // MARK: - H21-01: Successful file replacement preserves edited prior document & resources

    func testH21_01_SuccessfulFileChoicePreservesEditedDocumentAndResourcesAcrossBothSequences() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-01", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("a.md")
        let imgA = dir.appendingPathComponent("asset-a.png")
        let missingB = dir.appendingPathComponent("missing-b.md")
        let docC = dir.appendingPathComponent("c.md")
        try "![asset](asset-a.png)\nOriginal A\n".write(to: docA, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: imgA)
        try "# Readable C\n".write(to: docC, atomically: true, encoding: .utf8)

        // Sequence 1: Edited A -> unreadable B -> readable C.
        let incident1 = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft1 = IncidentDraft(incident1)
        let win1 = FeedbackMaterialWindow(draft1)
        openedWindows.append(win1.window!)
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting })

        win1.beginChooseDocumentForTesting(docA)
        XCTAssertTrue(waitUntil { !win1.isChoosingDocumentForTesting && win1.documentTextForTesting == "![asset](asset-a.png)\nOriginal A\n" })
        let attach1 = expectation(description: "attach imgA")
        win1.applyResourceSelectionAsync([imgA], validator: { _, _, _, _ in true }) { ok in
            XCTAssertTrue(ok)
            attach1.fulfill()
        }
        wait(for: [attach1], timeout: 5.0)
        let editedA = "![asset](asset-a.png)\nUnique UTF-8 编辑 A 🧪\n"
        win1.setEditorTextForTesting(editedA)

        // Choose unreadable B -> A moves to previousDocumentSlot.
        win1.beginChooseDocumentForTesting(missingB)
        XCTAssertTrue(waitUntil { !win1.isChoosingDocumentForTesting && win1.previousDocumentTextForTesting == editedA })

        // Choose readable C -> MUST NOT clear previousDocumentSlot!
        win1.beginChooseDocumentForTesting(docC)
        XCTAssertTrue(waitUntil { !win1.isChoosingDocumentForTesting && win1.documentTextForTesting == "# Readable C\n" })
        XCTAssertTrue(win1.canRestorePreviousDocumentForTesting, "Restore Previous Document must stay available for A")
        XCTAssertEqual(win1.previousDocumentTextForTesting, editedA)

        // Close & reopen, then restore A and verify BOTH text and selected resource!
        win1.window?.close()
        let win1Reopen = FeedbackMaterialWindow(draft1)
        openedWindows.append(win1Reopen.window!)
        XCTAssertTrue(waitUntil { win1Reopen.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(win1Reopen.documentTextForTesting, "# Readable C\n")
        XCTAssertTrue(win1Reopen.canRestorePreviousDocumentForTesting)
        win1Reopen.restorePreviousDocument()
        XCTAssertEqual(win1Reopen.documentTextForTesting, editedA)
        XCTAssertEqual(win1Reopen.currentResourcesForTesting, [imgA])

        // Sequence 2: Edited A -> readable C directly.
        let incident2 = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft2 = IncidentDraft(incident2)
        let win2 = FeedbackMaterialWindow(draft2)
        openedWindows.append(win2.window!)
        XCTAssertTrue(waitUntil { win2.hasCompletedInitialSpillProbeForTesting })
        win2.beginChooseDocumentForTesting(docA)
        XCTAssertTrue(waitUntil { !win2.isChoosingDocumentForTesting && win2.documentTextForTesting == "![asset](asset-a.png)\nOriginal A\n" })
        let attach2 = expectation(description: "attach imgA 2")
        win2.applyResourceSelectionAsync([imgA], validator: { _, _, _, _ in true }) { ok in
            XCTAssertTrue(ok)
            attach2.fulfill()
        }
        wait(for: [attach2], timeout: 5.0)
        win2.setEditorTextForTesting(editedA)
        win2.beginChooseDocumentForTesting(docC)
        XCTAssertTrue(waitUntil { !win2.isChoosingDocumentForTesting && win2.documentTextForTesting == "# Readable C\n" })
        XCTAssertTrue(win2.canRestorePreviousDocumentForTesting)
        win2.window?.close()

        let win2Reopen = FeedbackMaterialWindow(draft2)
        openedWindows.append(win2Reopen.window!)
        XCTAssertTrue(waitUntil { win2Reopen.hasCompletedInitialSpillProbeForTesting })
        win2Reopen.restorePreviousDocument()
        XCTAssertEqual(win2Reopen.documentTextForTesting, editedA)
        XCTAssertEqual(win2Reopen.currentResourcesForTesting, [imgA])
    }

    // MARK: - H21-02: Quota cleanup cannot evict another open window's adopted backing spill

    func testH21_02_QuotaCleanupPinsOpenWindowAdoptedBackingSpillAcrossCloseAndQuit() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-02", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        // Reduced quotas mirroring 24 / 48 / 64 MiB proportions.
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 2400
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 4800
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 6400

        let bodyA = "A-PAYLOAD-" + String(repeating: "a", count: 2800)
        let bodyB = "B-PAYLOAD-" + String(repeating: "b", count: 3800)

        let incA = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draftA = IncidentDraft(incA)
        let winA1 = FeedbackMaterialWindow(draftA)
        openedWindows.append(winA1.window!)
        XCTAssertTrue(waitUntil { winA1.hasCompletedInitialSpillProbeForTesting })
        winA1.setSourceTextForTesting(bodyA)
        XCTAssertFalse(winA1.windowShouldClose(winA1.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !winA1.isSpillSaveInFlightForTesting && winA1.isClosedForTesting })

        // Reopen A unchanged (adopts A's backing spill file on disk).
        let winA2 = FeedbackMaterialWindow(draftA)
        openedWindows.append(winA2.window!)
        XCTAssertTrue(waitUntil(timeout: 5.0) { winA2.hasCompletedInitialSpillProbeForTesting && winA2.sampleTextForTesting == bodyA })

        // Now open B (3800 B) and attempt to close B -> together A (2800+) + B (3800+) > 6400 total cap!
        // B MUST NOT evict A's sole backing spill; B gets recoverable quota error while A stays intact!
        var bGotOversizedAlert = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            bGotOversizedAlert = true
            return .keepOpen
        }
        let incB = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let winB = FeedbackMaterialWindow(IncidentDraft(incB))
        openedWindows.append(winB.window!)
        XCTAssertTrue(waitUntil { winB.hasCompletedInitialSpillProbeForTesting })
        winB.setSourceTextForTesting(bodyB)
        XCTAssertFalse(winB.windowShouldClose(winB.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !winB.isSpillSaveInFlightForTesting && bGotOversizedAlert })

        // Close A unchanged -> H24-11 verifies backing file off-main, closes cleanly, and reopening A reloads bodyA byte-for-byte!
        XCTAssertFalse(winA2.windowShouldClose(winA2.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !winA2.isSpillSaveInFlightForTesting && winA2.isClosedForTesting })
        let winA3 = FeedbackMaterialWindow(draftA)
        openedWindows.append(winA3.window!)
        XCTAssertTrue(waitUntil(timeout: 5.0) { winA3.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(winA3.sampleTextForTesting, bodyA, "A's adopted backing spill must survive B's quota check byte-for-byte")
    }

    // MARK: - H21-03: Discard Edits after oversized save failure preserves last good saved backing version

    func testH21_03_DiscardEditsAfterOversizedReplacementPreservesLastSavedBackingVersion() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-03", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 2000
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 4800
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 8000

        let savedBody = "SAVED-V1-" + String(repeating: "s", count: 2600)
        let oversizedEdit = "UNSAVED-HUGE-" + String(repeating: "x", count: 5200)

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(inc)
        let win1 = FeedbackMaterialWindow(draft)
        openedWindows.append(win1.window!)
        XCTAssertTrue(waitUntil { win1.hasCompletedInitialSpillProbeForTesting })
        win1.setIncludeDiagnosticsForTesting(false)
        win1.setSourceTextForTesting(savedBody)
        XCTAssertFalse(win1.windowShouldClose(win1.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win1.isSpillSaveInFlightForTesting && win1.isClosedForTesting })

        // Reopen clean saved version, grow beyond 4800-byte entry limit, close, and choose Discard Edits!
        let win2 = FeedbackMaterialWindow(draft)
        openedWindows.append(win2.window!)
        XCTAssertTrue(waitUntil(timeout: 5.0) { win2.hasCompletedInitialSpillProbeForTesting && win2.sampleTextForTesting == savedBody })

        var choseDiscardEdits = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            choseDiscardEdits = true
            return .discardAndClose
        }
        win2.setSourceTextForTesting(oversizedEdit)
        XCTAssertFalse(win2.windowShouldClose(win2.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { choseDiscardEdits && win2.isClosedForTesting })

        // Reopen: the original saved 2600-byte version & diagnostics preference MUST still be intact on disk!
        let win3 = FeedbackMaterialWindow(draft)
        openedWindows.append(win3.window!)
        XCTAssertTrue(waitUntil(timeout: 5.0) { win3.hasCompletedInitialSpillProbeForTesting })
        XCTAssertEqual(win3.sampleTextForTesting, savedBody, "Discard Edits must keep the last good saved backing spill")
        XCTAssertFalse(win3.draft.includeDiagnostics)
    }

    // MARK: - H21-04: Quit waits for in-flight initial/retry spill probes and persists edits made during lookup

    func testH21_04_QuitWaitsForInFlightSpillProbeAndPersistsOversizedEditsOrWarns() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-04", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 8192
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 16384

        // Hold initial directory enumeration while user edits oversized text, then initiate Quit!
        let probeEntered = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        var holdOnce = true
        let lock = NSLock()
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { d in
            lock.lock()
            let shouldHold = holdOnce
            holdOnce = false
            lock.unlock()
            if shouldHold {
                probeEntered.signal()
                _ = releaseProbe.wait(timeout: .now() + 5.0)
            }
            let urls = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
            return urls.compactMap { u -> (url: URL, mtime: Date, size: Int)? in
                guard u.pathExtension == "json",
                      let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                      let sz = v.fileSize else { return nil }
                return (u, v.contentModificationDate ?? .distantPast, sz)
            }
        }

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(inc)
        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 3.0), .success)
        XCTAssertFalse(win.hasCompletedInitialSpillProbeForTesting)

        let pastedOversized = "RAM-ONLY-EDIT-" + String(repeating: "z", count: 2048)
        win.setSourceTextForTesting(pastedOversized)

        // Termination check MUST see pending probe and return a non-nil batchID instead of skipping!
        let batchID = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batchID, "Termination must defer while initial spill probe is still in flight")
        XCTAssertTrue(FeedbackMaterialWindow.hasOpenWindowsWithPendingSpillProbe)

        var waitOutcome: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batchID, timeout: 4.0) { ok in
            waitOutcome = ok
        }
        // Release the slow listing -> probe finishes -> automatically saves the 2048-byte RAM edit to disk -> waiter resolves true!
        releaseProbe.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { waitOutcome != nil })
        XCTAssertEqual(waitOutcome, true, "Once probe completes, dirty oversized edits must spill durably before quit resolves")

        // Verify durable readback on disk!
        let spillFile = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                .first(where: { $0.lastPathComponent.hasPrefix(inc.id.uuidString) && $0.pathExtension == "json" })
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: spillFile.path))
        let persistedText = try String(contentsOf: spillFile, encoding: .utf8)
        XCTAssertTrue(persistedText.contains("RAM-ONLY-EDIT-"))

        // Control: when probe stays blocked past timeout, termination waiter MUST return false (cancelable quit warning)!
        let inc2 = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let stuckEntered = DispatchSemaphore(value: 0)
        let releaseStuck = DispatchSemaphore(value: 0)
        defer {
            FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
            releaseStuck.signal()
        }
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            stuckEntered.signal()
            _ = releaseStuck.wait(timeout: .now() + 5.0)
            return []
        }
        let win2 = FeedbackMaterialWindow(IncidentDraft(inc2))
        FeedbackMaterialWindow.registerRetainedForTesting(win2)
        openedWindows.append(win2.window!)
        XCTAssertEqual(stuckEntered.wait(timeout: .now() + 3.0), .success)
        win2.setSourceTextForTesting("STUCK-EDIT-" + String(repeating: "q", count: 2048))
        let batch2 = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(batch2)
        var timeoutOutcome: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: batch2, timeout: 0.12) { ok in
            timeoutOutcome = ok
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) { timeoutOutcome != nil })
        XCTAssertEqual(timeoutOutcome, false, "Timed-out probe with unsaved edits must fail quit flush so warning appears")
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = nil
        releaseStuck.signal()
        XCTAssertTrue(waitUntil(timeout: 3.0) { win2.hasCompletedInitialSpillProbeForTesting && !win2.isSpillSaveInFlightForTesting })
    }

    // MARK: - H21-05: Disk-only drafts preserve alternate-deletion confirmation & resource warnings

    @MainActor
    func testH21_05_DiskOnlyDraftsRetainAlternateConfirmationAndSelectedResourceWarnings() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-05", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 1024
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 16384
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 32768

        let docA = dir.appendingPathComponent("docA.md")
        let resImg = dir.appendingPathComponent("diagram.png")
        let missing1 = dir.appendingPathComponent("missing1.md")
        let missing2 = dir.appendingPathComponent("missing2.md")
        try ("![d](diagram.png)\n" + String(repeating: "A", count: 900)).write(to: docA, atomically: true, encoding: .utf8)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: resImg)

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let draftID = store.trackingIncident.id
        let win = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })

        // Create fragment + edited docA (with selected resource!) -> fail replacement 1 -> paste fallback -> fail replacement 2 -> docA (with resource) becomes an alternate!
        win.setEditorTextForTesting("# Frag\n" + String(repeating: "f", count: 500))
        win.applyChosenDocument(docA)
        let attExp = expectation(description: "attach resource")
        win.applyResourceSelectionAsync([resImg], validator: { _, _, _, _ in true }) { ok in
            XCTAssertTrue(ok)
            attExp.fulfill()
        }
        wait(for: [attExp], timeout: 5.0)
        win.applyChosenDocument(missing1)
        win.setEditorTextForTesting("# Fallback 2\n" + String(repeating: "g", count: 600))
        win.applyChosenDocument(missing2)

        // Before closing: both checks are true.
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedAlternateOrProtectedMaterials(for: draftID))
        XCTAssertTrue(FeedbackMaterialWindow.hasSelectedResources(for: draftID))

        // Close window -> combined size > 1024 B spills to disk-only and releases RAM archive!
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { !win.isSpillSaveInFlightForTesting && win.isClosedForTesting })
        XCTAssertEqual(FeedbackMaterialWindow.retainedCountForTesting, 0)
        XCTAssertEqual(FeedbackMaterialWindow.preservedStateCountForTesting, 0)

        // After closing (disk-only!): BOTH alternate confirmation AND selected-resource warning MUST stay true!
        XCTAssertTrue(
            FeedbackMaterialWindow.hasUnresolvedAlternateOrProtectedMaterials(for: draftID),
            "Closed disk-only draft with alternates must still require alternate-deletion confirmation"
        )
        XCTAssertTrue(
            FeedbackMaterialWindow.hasSelectedResources(for: draftID),
            "Closed disk-only draft with a resource in an alternate must still warn on eviction export"
        )

        // Canceling parent Discard Draft prompt preserves all files on disk!
        var confirmationPrompted = false
        store.confirmDiscardUnresolvedMaterialsForTesting = { id in
            XCTAssertEqual(id, draftID)
            confirmationPrompted = true
            return false
        }
        var discardResult: Bool?
        store.discardCurrentDraft { discardResult = $0 }
        XCTAssertTrue(confirmationPrompted, "Parent Discard Draft must prompt for disk-only alternates")
        XCTAssertEqual(discardResult, false)
        let survivingSpills = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(draftID.uuidString) && $0.pathExtension == "json" }
        XCTAssertFalse(survivingSpills.isEmpty)
    }

    // MARK: - H21-06: Delayed background diagnostics must not invalidate ZIP when diagnostics are excluded

    func testH21_06_DelayedDiagnosticsSummaryDoesNotCancelOrInvalidateZIPWhenExcluded() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-06", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let zipDest = dir.appendingPathComponent("repro.zip")

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let parentDraft = IncidentDraft(inc)
        parentDraft.includeDiagnostics = false
        parentDraft.explicitDiagnosticsChoice = true
        parentDraft.diagnosticsEditRevision = 1
        parentDraft.customDiagnostics = "Initial diagnostics"
        parentDraft.diagnosticsContentRevision = 1

        let win = FeedbackMaterialWindow(parentDraft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setEditorTextForTesting("# Reproduction Sample\n")
        win.setIncludeDiagnosticsForTesting(false)

        // Hold ZIP writer mid-commit while a delayed Quick Look diagnostic summary arrives with includeDiagnostics == false!
        let writeEntered = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        var observedCancelledDuringWrite = false
        let preparedPkg = try FeedbackReproduction.prepare(
            source: "# Reproduction Sample\n",
            mode: "sample",
            diagnostics: "",
            incident: inc.id,
            originalURL: nil,
            resources: [],
            provenance: "test"
        )
        win.zipWriterForTesting = { _, dest, isCancelled, commit in
            writeEntered.signal()
            _ = releaseWrite.wait(timeout: .now() + 5.0)
            observedCancelledDuringWrite = isCancelled()
            if commit() {
                try Data("ZIP-BYTES".utf8).write(to: dest)
            }
        }
        win.writePackageAsync(to: zipDest, package: preparedPkg)
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 3.0), .success)

        // Deliver delayed diagnostic summary while diagnostics are OFF!
        let baseEditRev = win.draft.diagnosticsEditRevision
        let baseContentRev = win.draft.diagnosticsContentRevision
        let updatedParent = IncidentDraft(inc)
        updatedParent.includeDiagnostics = false
        updatedParent.explicitDiagnosticsChoice = true
        updatedParent.diagnosticsEditRevision = baseEditRev
        updatedParent.customDiagnostics = "Initial diagnostics\nQuickLook summary appended late"
        updatedParent.diagnosticsContentRevision = baseContentRev + 1
        FeedbackMaterialWindow.syncLiveParentDraftIfOpen(updatedParent)

        releaseWrite.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { win.packageURLForTesting == zipDest })
        XCTAssertFalse(observedCancelledDuringWrite, "Excluded diagnostics update must not cancel an in-flight ZIP write")
        XCTAssertTrue(win.isShowZIPEnabledForTesting)

        // Deliver ANOTHER delayed diagnostic summary AFTER success with diagnostics still OFF -> Show ZIP MUST remain available!
        let updatedParent2 = IncidentDraft(inc)
        updatedParent2.includeDiagnostics = false
        updatedParent2.explicitDiagnosticsChoice = true
        updatedParent2.diagnosticsEditRevision = baseEditRev
        updatedParent2.customDiagnostics = "Initial diagnostics\nSecond late summary"
        updatedParent2.diagnosticsContentRevision = baseContentRev + 2
        FeedbackMaterialWindow.syncLiveParentDraftIfOpen(updatedParent2)
        XCTAssertEqual(win.packageURLForTesting, zipDest, "Post-save excluded diagnostics update must keep Show ZIP intact")
        XCTAssertTrue(win.isShowZIPEnabledForTesting)

        // Control: when diagnostics ARE included, changed diagnostic content MUST invalidate the saved ZIP!
        let includedParent = IncidentDraft(inc)
        includedParent.includeDiagnostics = true
        includedParent.explicitDiagnosticsChoice = true
        includedParent.diagnosticsEditRevision = baseEditRev + 10
        includedParent.customDiagnostics = "Included diagnostics v1"
        includedParent.diagnosticsContentRevision = baseContentRev + 10
        FeedbackMaterialWindow.syncLiveParentDraftIfOpen(includedParent)
        XCTAssertNil(win.packageURLForTesting, "Enabling diagnostics must invalidate prior excluded ZIP")

        win.zipWriterForTesting = { _, dest, _, commit in
            if commit() { try Data("ZIP-INCL".utf8).write(to: dest) }
        }
        win.writePackageAsync(to: zipDest, package: preparedPkg)
        XCTAssertTrue(waitUntil(timeout: 5.0) { win.packageURLForTesting == zipDest })

        let includedParent2 = IncidentDraft(inc)
        includedParent2.includeDiagnostics = true
        includedParent2.explicitDiagnosticsChoice = true
        includedParent2.diagnosticsEditRevision = baseEditRev + 10
        includedParent2.customDiagnostics = "Included diagnostics v2"
        includedParent2.diagnosticsContentRevision = baseContentRev + 11
        FeedbackMaterialWindow.syncLiveParentDraftIfOpen(includedParent2)
        XCTAssertNil(win.packageURLForTesting, "Changing included diagnostics content must invalidate saved ZIP")
    }

    // MARK: - H21-07: Quit skips renewed warning after all populated slots are manually rescued, until edited

    func testH21_07_QuitSkipsRenewedWarningAfterManualPlainTextRescueUntilFurtherEdit() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-07", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir
        FeedbackMaterialWindow.maxPreservedByteBudgetForTesting = 512
        FeedbackMaterialWindow.maxSpillEntryBytesForTesting = 1024
        FeedbackMaterialWindow.maxSpillTotalBytesForTesting = 2048

        let inc = ErrorIncident(kind: .renderer, source: .app, stage: "display")
        let draft = IncidentDraft(inc)
        draft.includeDiagnostics = false
        draft.notes = ""
        let win = FeedbackMaterialWindow(draft)
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setIncludeDiagnosticsForTesting(false)

        let hugeBody = "HUGE-SAMPLE-" + String(repeating: "m", count: 1600)
        win.setSourceTextForTesting(hugeBody)

        // Automatic spill fails on close (> 1024 B entry cap) -> user chooses Keep Open then Save Plain Text!
        var alerted = false
        FeedbackMaterialWindow.confirmOversizedCloseAlertForTesting = { _ in
            alerted = true
            return .keepOpen
        }
        XCTAssertFalse(win.windowShouldClose(win.window!))
        XCTAssertTrue(waitUntil(timeout: 5.0) { alerted && !win.isSpillSaveInFlightForTesting })
        XCTAssertTrue(FeedbackMaterialWindow.hasUnresolvedSpillFailures)

        let rescuedPath = dir.appendingPathComponent("rescued.md")
        win.savePlainTextDestinationProviderForTesting = { rescuedPath }
        let saveDone = expectation(description: "plain text rescued")
        win.savePlainTextDraftForTesting { ok in
            XCTAssertTrue(ok)
            saveDone.fulfill()
        }
        wait(for: [saveDone], timeout: 5.0)

        // Now Quit WITHOUT editing further -> off-main survival check verifies the rescued file
        // exists on disk without triggering a doomed oversized spill or quit warning (H21-07, H22-01)!
        let quitBatch = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        if let quitBatch {
            var rescuedQuitOK: Bool?
            FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: quitBatch, timeout: 4.0) { ok in
                rescuedQuitOK = ok
            }
            XCTAssertTrue(waitUntil(timeout: 5.0) { rescuedQuitOK != nil })
            XCTAssertEqual(rescuedQuitOK, true, "Fully rescued unchanged oversized draft with surviving file must approve clean quit")
        }
        XCTAssertFalse(FeedbackMaterialWindow.hasUnresolvedSpillFailures)

        // Any subsequent 1-byte edit invalidates rescue coverage -> Quit MUST attempt spill & flag failure again!
        win.setSourceTextForTesting(hugeBody + "!")
        let quitBatchAfterEdit = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
        XCTAssertNotNil(quitBatchAfterEdit, "A 1-byte edit after manual rescue must trigger termination save/warning")
        var afterEditOK: Bool?
        FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: quitBatchAfterEdit, timeout: 4.0) { ok in
            afterEditOK = ok
        }
        XCTAssertTrue(waitUntil(timeout: 5.0) { afterEditOK != nil })
        XCTAssertEqual(afterEditOK, false)
    }

    // MARK: - H21-08: Failed settings-history clear survives draft switch (A -> B) without touching B's edits

    @MainActor
    func testH21_08_SettingsHistoryClearOutcomeSurvivesDraftSwitchWithoutOverwritingDraftB() {
        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let draftAID = store.trackingIncident.id
        store.notes = "Draft A notes"
        _ = store.applyGeneratedDiagnostics("Diag A")

        // Begin Clear Settings History while on Draft A, then switch to Draft B with user edits!
        let reqFail = store.beginClearSettingsHistoryRequest()
        let revA = store.diagnosticsContentRevision
        store.startNewReport(preserveCurrent: true)
        let draftBID = store.trackingIncident.id
        XCTAssertNotEqual(draftAID, draftBID)
        _ = store.applyGeneratedDiagnostics("Diag B")
        store.diagnostics = "User manually edited diagnostics in B"

        // Failure callback returns while Draft B is active -> failure banner MUST appear & B's edits stay intact!
        var regeneratedOnFail = false
        store.applyClearSettingsHistoryResult(
            cleared: false,
            expectingIncidentID: draftAID,
            requestID: reqFail,
            expectingDiagnosticsContentRevision: revA,
            regenerate: { regeneratedOnFail = true }
        )
        XCTAssertNotNil(store.settingsHistoryClearFailure, "Clear Settings History failure must remain visible after switching A -> B")
        XCTAssertEqual(store.diagnostics, "User manually edited diagnostics in B")
        XCTAssertFalse(regeneratedOnFail)

        // Switching back to A preserves the failure banner too!
        XCTAssertTrue(store.restorePreviousDraft(draftAID))
        XCTAssertNotNil(store.settingsHistoryClearFailure)

        // Now start a second clear on A, switch to B, and let it succeed -> clears banner WITHOUT overwriting B's diagnostics!
        let reqOK = store.beginClearSettingsHistoryRequest()
        XCTAssertTrue(store.restorePreviousDraft(draftBID))
        var regeneratedOnOtherDraft = false
        store.applyClearSettingsHistoryResult(
            cleared: true,
            expectingIncidentID: draftAID,
            requestID: reqOK,
            expectingDiagnosticsContentRevision: revA,
            regenerate: { regeneratedOnOtherDraft = true }
        )
        XCTAssertNil(store.settingsHistoryClearFailure)
        XCTAssertFalse(regeneratedOnOtherDraft, "Delayed clear from draft A must not overwrite draft B's diagnostics")
        XCTAssertEqual(store.diagnostics, "User manually edited diagnostics in B")
    }

    // MARK: - H21-09: Full blocking stdout pipe must not suppress TSV truncation warning on writable stderr

    func testH21_09_FullStdoutPipeDoesNotSuppressTSVTruncationWarningOnStderr() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-09", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let inURL = dir.appendingPathComponent("data.tsv")
        let outURL = dir.appendingPathComponent("out.pdf")
        try "a\tb\n1\t2\n".write(to: inURL, atomically: true, encoding: .utf8)

        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&stdoutPipe), 0)
        XCTAssertEqual(Darwin.pipe(&stderrPipe), 0)
        defer {
            for fd in [stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1]] where fd >= 0 {
                Darwin.close(fd)
            }
        }

        // Fill stdoutPipe to capacity while keeping its read end open so any blocking write to stdout stalls!
        let priorFlags = Darwin.fcntl(stdoutPipe[1], F_GETFL)
        _ = Darwin.fcntl(stdoutPipe[1], F_SETFL, priorFlags | O_NONBLOCK)
        let chunk = [UInt8](repeating: 0x41, count: 4096)
        while Darwin.write(stdoutPipe[1], chunk, chunk.count) > 0 {}
        _ = Darwin.fcntl(stdoutPipe[1], F_SETFL, priorFlags) // restore blocking mode!

        // Drain stderr continuously on a background reader thread.
        var stderrData = Data()
        let stderrDone = DispatchSemaphore(value: 0)
        let stderrReadFD = stderrPipe[0]
        DispatchQueue.global(qos: .userInitiated).async {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(stderrReadFD, &buf, buf.count)
                if n > 0 { stderrData.append(buf, count: n) }
                else { break }
            }
            stderrDone.signal()
        }

        let exited = expectation(description: "CLI exporter exited within deadline")
        var exitCode: Int32 = -1
        let exporter = CLIExporter(rawInputURL: inURL, outputURL: outURL, exitHandler: { code in
            exitCode = code
            exited.fulfill()
        })
        exporter.terminalStdoutFDForTesting = stdoutPipe[1]
        exporter.terminalStderrFDForTesting = stderrPipe[1]
        exporter.terminalOutputGraceSecondsForTesting = 0.25
        exporter.recordTSVCompletenessStatusForTesting(
            statusValue: ["status": "completed", "tsvLimited": true],
            evaluationError: nil,
            byteTruncated: true,
            languagePreference: "en"
        )
        DispatchQueue.global(qos: .userInitiated).async {
            exporter.finishSuccessForTesting()
        }

        wait(for: [exited], timeout: 3.0)
        // H23-12 / H24-36: Full stdout pipe drops the mandatory stdout record so exit is 74
        // (EX_IOERR) while writable stderr still delivers the TSV truncation warning intact!
        XCTAssertEqual(exitCode, 74)
        Darwin.close(stderrPipe[1])
        stderrPipe[1] = -1
        XCTAssertEqual(stderrDone.wait(timeout: .now() + 2.0), .success)

        let stderrText = String(decoding: stderrData, as: UTF8.self)
        let expectedWarning = "Warning: TSV PDF export is a limited preview (row, cell, or 500 KB limit reached); some rows or cells were omitted."
        XCTAssertTrue(stderrText.contains(expectedWarning), "Writable stderr must receive TSV truncation warning even when stdout pipe is full; got: \(stderrText)")
        XCTAssertEqual(stderrText.components(separatedBy: expectedWarning).count - 1, 1, "Warning must be emitted exactly once")
    }

    // MARK: - H21-10: Malformed TSV flag paired with false must surface completeness warning

    func testH21_10_MalformedTSVFlagPairedWithFalseSurfacesUnknownCompletenessWarning() {
        let unknownWarning = "Warning: TSV completeness could not be verified; some rows or cells may be omitted.\n"
        let limitedWarning = "Warning: TSV PDF export is a limited preview (row, cell, or 500 KB limit reached); some rows or cells were omitted.\n"

        // Both permutations of false + string/null must emit unknown-completeness warning!
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": false, "tsvTruncated": "true"], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            unknownWarning
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": "false", "tsvTruncated": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            unknownWarning
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": false, "tsvTruncated": NSNull()], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            unknownWarning
        )
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": NSNull(), "tsvTruncated": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            unknownWarning
        )

        // Confirmed positive limit survives even if sibling flag is malformed!
        XCTAssertEqual(
            CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": true, "tsvTruncated": "bad"], evaluationError: nil, byteTruncated: false, languagePreference: "en"),
            limitedWarning
        )

        // Valid single-flag and two-flag complete shapes return nil!
        XCTAssertNil(CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"))
        XCTAssertNil(CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvTruncated": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"))
        XCTAssertNil(CLIErrorGuidance.evaluateTSVStatusWarning(statusValue: ["tsvLimited": false, "tsvTruncated": false], evaluationError: nil, byteTruncated: false, languagePreference: "en"))
    }

    // MARK: - H21-11: Document switch ignores old DOM's readingJourney & diagramAction until new DOM commits

    func testH21_11_DocumentSwitchIgnoresOldDOMEventsUntilNewDOMCommits() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-11", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docA = dir.appendingPathComponent("docA.md")
        let docB = dir.appendingPathComponent("docB.md")
        try "# Doc A\n".write(to: docA, atomically: true, encoding: .utf8)
        try "# Doc B\n".write(to: docB, atomically: true, encoding: .utf8)

        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let coord = MarkdownWebView.Coordinator(appearancePreferences: isolation.preference)
        coord.currentWebView = webView
        coord.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: "# Doc A\n",
            fileURL: docA,
            appearanceMode: .light,
            resolvedTheme: "light"
        )
        let genA = coord.errorRegistry.scope.uuidString

        // Rebind to B while holding B's background image analysis so B's DOM has NOT committed yet!
        let analysisEntered = expectation(description: "B analysis entered")
        let releaseAnalysis = DispatchSemaphore(value: 0)
        defer { releaseAnalysis.signal() }
        coord.renderAnalysisProviderForTesting = { _, _, _, _ in
            analysisEntered.fulfill()
            _ = releaseAnalysis.wait(timeout: .now() + 5.0)
            return nil
        }
        coord.renderJavaScriptEvaluatorForTesting = { _, cb in
            cb(.success(["status": "completed"]))
        }
        coord.render(
            webView: webView,
            content: "# Doc B\n",
            fileURL: docB,
            viewMode: .preview,
            appearanceMode: .light,
            baseFontSize: 16,
            enableMermaid: false,
            enableKatex: false,
            enableEmoji: false,
            enableTypst: false,
            codeHighlightTheme: "github",
            collapseBlockquotesByDefault: false,
            showLineNumbers: false,
            showCopyButtons: true,
            nativeToolbarWidth: 296
        )
        wait(for: [analysisEntered], timeout: 3.0)

        // Inject readingJourney and diagramAction from the still-visible DOM of A during the switch gap!
        let docBID = ReadingJourneyStore.documentID(docB)
        let journeyBodyA: [String: Any] = [
            "action": "save",
            "generation": genA,
            "documentId": docBID,
            "state": ["id": "sec-a", "hash": "aaaa", "index": 0, "top": 12.0, "scrollY": 420.0, "zoom": 1.25]
        ]
        XCTAssertFalse(
            coord.routeReadingJourneyBody(journeyBodyA, webView: webView),
            "Old DOM A's readingJourney event during switch must be rejected before B commits"
        )
        XCTAssertNil(
            ReadingJourneyStore.shared.state(for: docB),
            "Old DOM A's readingJourney event during switch must NEVER be persisted under doc B"
        )

        let diagBodyA: [String: Any] = [
            "action": "copySVG",
            "generation": genA,
            "requestId": 1,
            "diagramId": "diag-0",
            "kind": "mermaid",
            "svg": "<svg xmlns='http://www.w3.org/2000/svg'></svg>"
        ]
        XCTAssertFalse(
            coord.routeDiagramActionBody(diagBodyA, webView: webView),
            "Old DOM A's diagramAction during switch must be rejected before B commits"
        )
        XCTAssertTrue(webView.subviews.compactMap { $0 as? IncidentNotice }.isEmpty)

        // Release B's analysis and let B commit -> B's own readingJourney events MUST now work!
        releaseAnalysis.signal()
        XCTAssertTrue(waitUntil(timeout: 4.0) { coord.lastCommittedContentForTesting?.url == docB })
        let genB = coord.errorRegistry.scope.uuidString
        let journeyBodyB: [String: Any] = [
            "action": "save",
            "generation": genB,
            "documentId": docBID,
            "state": ["id": "sec-b", "hash": "bbbb", "index": 1, "top": 24.0, "scrollY": 770.0, "zoom": 1.1]
        ]
        XCTAssertTrue(coord.routeReadingJourneyBody(journeyBodyB, webView: webView))
        let savedB = ReadingJourneyStore.shared.state(for: docB)
        XCTAssertNotNil(savedB, "Committed doc B must persist its own readingJourney events")
        XCTAssertEqual(savedB?.scrollY ?? 0, 770.0, accuracy: 0.1)
    }

    // MARK: - H21-12: Active v2 Quick Look ledger missing `editorsRestored` must remain unresolved

    func testH21_12_ActiveV2QuickLookLedgerMissingEditorsRestoredRemainsUnresolved() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-12", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. Active v2 record missing `editorsRestored` -> MUST return false and preserve the record!
        let missingFlagURL = dir.appendingPathComponent("v2-missing-flag.json")
        let missingPayload: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-missing-flag",
            "transactionState": "active",
            "preEditors": ["public.markdown": "com.example.Editor"],
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "priorPluginElection": "enabled",
            "pluginElectionRollbackState": "not-needed",
        ]
        try JSONSerialization.data(withJSONObject: missingPayload, options: [.sortedKeys]).write(to: missingFlagURL)

        var restoredCalls: [(String, String)] = []
        let okMissing = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: missingFlagURL,
            currentEditorProvider: { _ in "com.xykong.Markdown" },
            setEditorProvider: { uti, app in restoredCalls.append((uti, app)); return noErr }
        )
        XCTAssertFalse(okMissing, "Active v2 ledger missing editorsRestored must not retire as successful")
        XCTAssertTrue(FileManager.default.fileExists(atPath: missingFlagURL.path), "Incomplete v2 ledger must be preserved")
        XCTAssertTrue(restoredCalls.isEmpty)

        // 2. Explicit `editorsRestored: false` restores com.example.Editor and retires!
        let falseFlagURL = dir.appendingPathComponent("v2-false-flag.json")
        var falsePayload = missingPayload
        falsePayload["transactionID"] = "tx-false-flag"
        falsePayload["editorsRestored"] = false
        try JSONSerialization.data(withJSONObject: falsePayload, options: [.sortedKeys]).write(to: falseFlagURL)
        var liveEditor = "com.xykong.Markdown"
        let okFalse = QuickLookRegistration.reconcileInterruptedGUILedger(
            at: falseFlagURL,
            currentEditorProvider: { _ in liveEditor },
            setEditorProvider: { _, app in liveEditor = app; return noErr }
        )
        XCTAssertTrue(okFalse)
        XCTAssertEqual(liveEditor, "com.example.Editor")
        XCTAssertFalse(FileManager.default.fileExists(atPath: falseFlagURL.path))

        // 3. Explicit `editorsRestored: true` retires cleanly without altering editors!
        let trueFlagURL = dir.appendingPathComponent("v2-true-flag.json")
        var truePayload = missingPayload
        truePayload["transactionID"] = "tx-true-flag"
        truePayload["editorsRestored"] = true
        try JSONSerialization.data(withJSONObject: truePayload, options: [.sortedKeys]).write(to: trueFlagURL)
        let okTrue = QuickLookRegistration.reconcileInterruptedGUILedger(at: trueFlagURL)
        XCTAssertTrue(okTrue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: trueFlagURL.path))
    }

    // MARK: - H21-13: Rate-limit recovery reconciles target on unlink and falls back to GitHub Issues list

    @MainActor
    func testH21_13_RateLimitBannerReconcilesOnUnlinkAndNeverOpensRemovedIssue() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let incidentID = UUID()
        let issue17 = FeedbackIssue(number: 17, title: "Issue 17", body: "", author: "a", createdAt: now)
        let fileURL = isolation.rootDirectory.appendingPathComponent("h21-13.json")
        var st = FeedbackFollowUpState()
        st.register(incident: incidentID, date: now)
        try st.associate(incident: incidentID, candidates: [issue17], manual: true, compact: false)
        try JSONEncoder().encode(st).write(to: fileURL)

        var openedURLs: [URL] = []
        let ctrl = makeFollowUpController(
            fileName: "h21-13.json",
            openURL: { url in
                openedURLs.append(url)
                return false // fail browser launch so selectable fallback is verified too!
            },
            now: { now }
        )
        XCTAssertTrue(waitUntil { ctrl.state.reports.count == 1 })

        // Trigger HTTP 403 rate limit on refresh -> captures .replySync banner pointing at Issue #17.
        let resetAt = Int(now.addingTimeInterval(600).timeIntervalSince1970)
        R21MockURLProtocol.handler = { req in
            return (403, req.url, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "\(resetAt)"], Data())
        }
        ctrl.refresh(force: true)
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrl.scopedFailures[.replySync] != nil })
        let bannerBefore = try XCTUnwrap(ctrl.scopedFailures[.replySync])
        XCTAssertEqual(bannerBefore.recoveryTitle, "Open on GitHub")

        // Unlink the sole Issue #17 while rate-limited!
        ctrl.confirmUnlinkIssueForTesting = { id, num in id == incidentID && num == 17 }
        var unlinked = false
        ctrl.unlinkIssue(for: incidentID, expectedIssueNumber: 17) { unlinked = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { unlinked })

        // Banner MUST have reconciled to Open GitHub Issues (NOT #17)!
        let bannerAfter = try XCTUnwrap(ctrl.scopedFailures[.replySync])
        XCTAssertEqual(bannerAfter.recoveryTitle, "Open GitHub Issues")
        XCTAssertEqual(bannerAfter.primaryAction, .openGitHubIssuesPage)

        // Activating EVEN a stale snapshot of `bannerBefore` MUST NOT open #17; it opens Issues list and sets visible selectable fallback!
        ctrl.performBannerPrimaryAction(for: bannerBefore)
        XCTAssertFalse(openedURLs.contains(issue17.url), "Unlinked Issue #17 must NEVER be opened")
        XCTAssertEqual(openedURLs.last, FeedbackFollowUpController.githubIssuesListURL)
        XCTAssertEqual(
            ctrl.failedCopyLinks[FeedbackFollowUpController.githubIssuesListLinkKey],
            FeedbackFollowUpController.githubIssuesListURL
        )
        XCTAssertNotNil(ctrl.scopedFailures[.githubIssuesListOpen])
    }

    // MARK: - H21-14: Dismissing browser-open failure keeps independent copy-link failure operable

    @MainActor
    func testH21_14_DismissingIssueOpenFailurePreservesIndependentCopyLinkFailure() throws {
        let now = Date()
        let incidentID = UUID()
        let issue22 = FeedbackIssue(number: 22, title: "Issue 22", body: "", author: "a", createdAt: now)
        let fileURL = isolation.rootDirectory.appendingPathComponent("h21-14.json")
        var st = FeedbackFollowUpState()
        st.register(incident: incidentID, date: now)
        try st.associate(incident: incidentID, candidates: [issue22], manual: true, compact: false)
        try JSONEncoder().encode(st).write(to: fileURL)

        let ctrl = makeFollowUpController(fileName: "h21-14.json", openURL: { _ in false })
        XCTAssertTrue(waitUntil { ctrl.state.reports.count == 1 })

        // Fail browser open, then fail Copy Link!
        XCTAssertFalse(ctrl.openIssueURL(issue22.url, forIncident: incidentID))
        let copyKey = FeedbackFollowUpController.issueCopyKey(incident: incidentID, issueNumber: 22)
        XCTAssertFalse(ctrl.copyReplyLink(issue22.url, forItemID: copyKey, writer: { _ in false }))
        XCTAssertNotNil(ctrl.scopedFailures[.issueOpen(incidentID)])
        XCTAssertNotNil(ctrl.scopedFailures[.copyLink(copyKey)])
        XCTAssertEqual(ctrl.failedCopyLinks[copyKey], issue22.url)

        // Dismiss outer browser-open error: copy failure & selectable URL MUST remain active and operable!
        ctrl.dismissFailure(for: .issueOpen(incidentID))
        XCTAssertNil(ctrl.scopedFailures[.issueOpen(incidentID)])
        XCTAssertEqual(ctrl.failedCopyLinks[copyKey], issue22.url)
        XCTAssertNotNil(ctrl.scopedFailures[.copyLink(copyKey)])

        // Render FeedbackFollowUpView into an NSHostingView to confirm the selectable link field is mounted!
        let hosting = ctrl.makeFollowUpHostingViewForTesting()
        hosting.frame = NSRect(x: 0, y: 0, width: 620, height: 500)
        hosting.layoutSubtreeIfNeeded()
        func findTextFields(in view: NSView) -> [NSTextField] {
            var result: [NSTextField] = []
            if let tf = view as? NSTextField { result.append(tf) }
            for sub in view.subviews { result.append(contentsOf: findTextFields(in: sub)) }
            return result
        }
        let hasSelectableURLField = findTextFields(in: hosting).contains {
            $0.stringValue == issue22.url.absoluteString && $0.isSelectable
        }
        XCTAssertTrue(hasSelectableURLField, "Selectable copy-failure URL field must remain rendered after dismissing .issueOpen")

        // Dismissing the copy failure cleanly clears it.
        ctrl.dismissFailedCopyLink(forItemID: copyKey)
        XCTAssertNil(ctrl.failedCopyLinks[copyKey])
        XCTAssertNil(ctrl.scopedFailures[.copyLink(copyKey)])
    }

    // MARK: - H21-15: Notification delivery banner clears when tracked unread targets are removed

    @MainActor
    func testH21_15_NotificationFailurePrunesRemovedTargetsAndClearsWhenEmpty() throws {
        let now = Date()
        let inc1 = UUID()
        let inc2 = UUID()
        let issue1 = FeedbackIssue(number: 101, title: "I1", body: "", author: "a", createdAt: now)
        let issue2 = FeedbackIssue(number: 102, title: "I2", body: "", author: "a", createdAt: now)
        let reply1 = FeedbackReply(id: 9001, author: "m", body: "Reply 1", createdAt: now, updatedAt: now)
        let reply2 = FeedbackReply(id: 9002, author: "m", body: "Reply 2", createdAt: now, updatedAt: now)

        let fileURL = isolation.rootDirectory.appendingPathComponent("h21-15.json")
        var st = FeedbackFollowUpState()
        st.register(incident: inc1, date: now)
        st.register(incident: inc2, date: now)
        try st.associate(incident: inc1, candidates: [issue1], manual: true, compact: false)
        try st.associate(incident: inc2, candidates: [issue2], manual: true, compact: false)
        st.merge(number: 101, replies: [reply1], compact: false)
        st.merge(number: 102, replies: [reply2], compact: false)
        try JSONEncoder().encode(st).write(to: fileURL)

        let ctrl = makeFollowUpController(fileName: "h21-15.json")
        XCTAssertTrue(waitUntil { ctrl.state.reports.count == 2 })

        // Reject notifications for BOTH unread issues!
        ctrl.notificationAdder = { _, cb in
            cb(NSError(domain: "TestNotif", code: 1))
        }
        ctrl.notifyNewReplies()
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrl.scopedFailures[.notificationDelivery] != nil })

        // Remove Issue #101 (unlink) -> banner MUST remain for surviving Issue #102!
        ctrl.confirmUnlinkIssueForTesting = { id, num in id == inc1 && num == 101 }
        var unlinked1 = false
        ctrl.unlinkIssue(for: inc1, expectedIssueNumber: 101) { unlinked1 = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { unlinked1 })
        XCTAssertNotNil(ctrl.scopedFailures[.notificationDelivery], "Notification banner must remain while Issue #102 still has failed delivery")

        // Unlink surviving Issue #102 and stop tracking report inc2 -> zero unread targets remain -> banner MUST disappear immediately!
        ctrl.confirmUnlinkIssueForTesting = { id, num in id == inc2 && num == 102 }
        var unlinked2 = false
        ctrl.unlinkIssue(for: inc2, expectedIssueNumber: 102) { unlinked2 = $0 }
        XCTAssertTrue(waitUntil(timeout: 5.0) { unlinked2 })
        ctrl.untrack(inc2)
        XCTAssertNil(ctrl.scopedFailures[.notificationDelivery], "Notification delivery banner must clear once no unread target remains")
    }

    // MARK: - H21-16: Immediate Discard Draft retry after cleanup failure does not falsely claim newer edits

    @MainActor
    func testH21_16_ImmediateDiscardRetryAfterCleanupFailureDoesNotClaimNewerUserEdits() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h21-16", isDirectory: true)
        let spillDir = dir.appendingPathComponent("spills", isDirectory: true)
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true)
        FeedbackMaterialWindow.spillDirectoryForTesting = spillDir

        let store = GeneralFeedbackDraftStore(languagePreferenceProvider: { "en" })
        let draftID = store.trackingIncident.id
        let win = FeedbackMaterialWindow(store.makeMaterialDraft())
        FeedbackMaterialWindow.registerRetainedForTesting(win)
        openedWindows.append(win.window!)
        XCTAssertTrue(waitUntil { win.hasCompletedInitialSpillProbeForTesting })
        win.setEditorTextForTesting("# Edited while open\n")

        // Force directory enumeration failure during first Discard Draft!
        var failEnum = true
        FeedbackMaterialWindow.spillDirectoryEnumeratorForTesting = { _ in
            if failEnum { throw CocoaError(.fileReadNoPermission) }
            return []
        }

        let firstDone = expectation(description: "first discard fails")
        store.discardCurrentDraft { ok in
            XCTAssertFalse(ok)
            firstDone.fulfill()
        }
        wait(for: [firstDone], timeout: 5.0)
        XCTAssertEqual(store.activeDiscardMaterialsFailureOwnerID, draftID)

        // Immediate retry without any user edits MUST NOT trigger post-failure-edits confirmation!
        failEnum = false
        var postFailureConfirmCalled = false
        store.confirmDiscardPostFailureEditsForTesting = { _ in
            postFailureConfirmCalled = true
            return true
        }
        let retryDone = expectation(description: "retry succeeds without false prompt")
        store.retryDiscardMaterialsFailure(expectedOwnerID: draftID) { ok in
            XCTAssertTrue(ok)
            retryDone.fulfill()
        }
        wait(for: [retryDone], timeout: 5.0)
        XCTAssertFalse(postFailureConfirmCalled, "Immediate cleanup retry must NOT claim newer user edits were made")
    }

    // MARK: - H21-17: Fallback paste status omits Restore Previous Document when no prior document exists

    func testH21_17_FallbackPasteGuidanceMatchesVisibleControlsWithAndWithoutPriorDocumentInAllLocales() throws {
        let missing = isolation.rootDirectory.appendingPathComponent("missing-h21-17.md")
        let priorDoc = isolation.rootDirectory.appendingPathComponent("prior-h21-17.md")
        try "# Prior\n".write(to: priorDoc, atomically: true, encoding: .utf8)

        // Case 1: NO prior document -> Restore Previous Document is hidden -> status MUST NOT name it in any of the 6 locales!
        let winNoPrior = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app, stage: "display")))
        openedWindows.append(winNoPrior.window!)
        XCTAssertTrue(waitUntil { winNoPrior.hasCompletedInitialSpillProbeForTesting })
        winNoPrior.setEditorTextForTesting("# Existing Fragment\n")
        winNoPrior.applyChosenDocument(missing)
        winNoPrior.setEditorTextForTesting("# Pasted Fallback\n")
        XCTAssertFalse(winNoPrior.canRestorePreviousDocumentForTesting)

        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            winNoPrior.applyLocalization()
            let pickerTitle = ErrorFeedback.text("Failed fragment")
            let restoreTitle = ErrorFeedback.text("Restore Previous Document")
            let status = winNoPrior.statusTextForTesting
            XCTAssertTrue(status.contains(pickerTitle), "Locale \(lang) must name visible picker '\(pickerTitle)'")
            XCTAssertFalse(status.contains(restoreTitle), "Locale \(lang) must NOT name hidden '\(restoreTitle)' when no previous document exists; got: \(status)")
        }

        // Case 2: WITH prior document -> Restore Previous Document is visible -> status names BOTH controls!
        let winWithPrior = FeedbackMaterialWindow(IncidentDraft(ErrorIncident(kind: .renderer, source: .app, stage: "display")))
        openedWindows.append(winWithPrior.window!)
        XCTAssertTrue(waitUntil { winWithPrior.hasCompletedInitialSpillProbeForTesting })
        winWithPrior.setEditorTextForTesting("# Existing Fragment\n")
        winWithPrior.applyChosenDocument(priorDoc)
        winWithPrior.applyChosenDocument(missing)
        winWithPrior.setEditorTextForTesting("# Pasted Fallback\n")
        XCTAssertTrue(winWithPrior.canRestorePreviousDocumentForTesting)

        for lang in ["en", "zh-Hans", "de", "es", "fr", "ar"] {
            LocalizationManager.apply(languageCode: lang)
            winWithPrior.applyLocalization()
            let pickerTitle = ErrorFeedback.text("Failed fragment")
            let restoreTitle = ErrorFeedback.text("Restore Previous Document")
            let status = winWithPrior.statusTextForTesting
            XCTAssertTrue(status.contains(pickerTitle), "Locale \(lang) must name '\(pickerTitle)'")
            XCTAssertTrue(status.contains(restoreTitle), "Locale \(lang) must name visible '\(restoreTitle)'")
        }
    }

    // MARK: - H21-18: Language refresh mid-sync after rate-limit expiry never renders raw `%@`

    @MainActor
    func testH21_18_LanguageRefreshDuringPostRateLimitSyncNeverExposesRawPlaceholder() throws {
        var currentTime = Date(timeIntervalSince1970: 1_800_000_000)
        let incidentID = UUID()
        let fileURL = isolation.rootDirectory.appendingPathComponent("h21-18.json")
        var st = FeedbackFollowUpState()
        st.register(incident: incidentID, date: currentTime)
        try JSONEncoder().encode(st).write(to: fileURL)

        let ctrl = makeFollowUpController(fileName: "h21-18.json", now: { currentTime })
        XCTAssertTrue(waitUntil { ctrl.state.reports.count == 1 })

        // 1. Trigger rate limit expiring in 60 seconds.
        let resetAt = Int(currentTime.addingTimeInterval(60).timeIntervalSince1970)
        R21MockURLProtocol.handler = { req in
            return (403, req.url, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "\(resetAt)"], Data())
        }
        ctrl.refresh(force: true)
        XCTAssertTrue(waitUntil(timeout: 5.0) { ctrl.scopedFailures[.replySync] != nil && !ctrl.status.isEmpty })
        XCTAssertFalse(ctrl.status.contains("%@"))

        // 2. Advance injected clock past expiry, suspend next HTTP response, start Check Now, then switch UI language!
        currentTime = currentTime.addingTimeInterval(120)
        let reqLock = NSLock()
        var reqStarted = false
        let releaseReq = DispatchSemaphore(value: 0)
        defer { releaseReq.signal() }
        R21MockURLProtocol.handler = { req in
            reqLock.lock(); reqStarted = true; reqLock.unlock()
            _ = releaseReq.wait(timeout: .now() + 5.0)
            return (200, req.url, [:], Data("[]".utf8))
        }
        ctrl.refresh(force: true)
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            reqLock.lock(); defer { reqLock.unlock() }; return reqStarted
        }, "Post-rate-limit refresh must start HTTP request once clock advances past expiry")

        for lang in ["zh-Hans", "ar", "de", "en"] {
            LocalizationManager.apply(languageCode: lang)
            ctrl.applyLocalizationToWindow()
            XCTAssertFalse(ctrl.status.contains("%@"), "Locale \(lang) exposed raw placeholder in status: \(ctrl.status)")
            XCTAssertNil(ctrl.scopedFailures[.replySync], "Expired rate-limit banner must be retired when sync resumes")
        }
        releaseReq.signal()
        XCTAssertTrue(waitUntil(timeout: 5.0) { !ctrl.isSyncingForTesting })
    }
}
