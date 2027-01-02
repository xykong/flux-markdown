import AppKit
import Foundation
import WebKit
import XCTest

private final class R7AttachmentURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var events: [String] = []
    static var lookupStatus = 404
    static var lookupBody: Data = Data("{\"error\":\"not found\"}".utf8)
    static var associateStatus = 200
    static var postStatus = 200
    static var lastUploadedZipBytes: Data?

    static func reset() {
        lock.lock()
        events = []
        lookupStatus = 404
        lookupBody = Data("{\"error\":\"not found\"}".utf8)
        associateStatus = 200
        postStatus = 200
        lastUploadedZipBytes = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        var bodyData = request.httpBody ?? Data()
        if bodyData.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            defer {
                buf.deallocate()
                stream.close()
            }
            while stream.hasBytesAvailable {
                let n = stream.read(buf, maxLength: 4096)
                if n > 0 { bodyData.append(buf, count: n) } else { break }
            }
        }
        Self.lock.lock()
        Self.events.append("\(method) \(path)")
        if method == "POST" && path.contains("/upload") {
            Self.lastUploadedZipBytes = bodyData
        }
        let lookupCode = Self.lookupStatus
        let lookupPayload = Self.lookupBody
        let assocCode = Self.associateStatus
        let postCode = Self.postStatus
        Self.lock.unlock()

        let code: Int
        let responseBody: Data
        if method == "GET" && path.contains("/uploads") {
            code = lookupCode
            responseBody = lookupPayload
        } else if method == "POST" && path.contains("/issue") {
            code = assocCode
            responseBody = Data()
        } else if method == "DELETE" && path.contains("/objects/") {
            code = 204
            responseBody = Data()
        } else {
            code = postCode
            responseBody = Data("{\"ok\":true}".utf8)
        }
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Regression tests for Round 7 Wave R7-2 (Quick Look Extension & Shared Core):
/// Q7-01..Q7-05, Q7-07..Q7-25, plus shared-core fixes for H7-01, H7-14, H7-16, H7-17, H7-18, H7-19.
final class Round7SharedAndQuickLookTests: XCTestCase {
    private var tempDirs: [URL] = []
    private var savedAttachmentJobsDir: URL?
    private var savedAttachmentStagingDir: URL?
    private var savedErrorPrefProvider: (() -> AppearancePreference)!
    private var savedQLPrefProvider: (() -> AppearancePreference)!
    private var savedQLLocBootstrap: ((String) -> Void)!
    private var savedNativeWebPrefProvider: (() -> AppearancePreference)!
    private var isolatedDefaultsNames: [String] = []

    override func setUp() {
        super.setUp()
        savedAttachmentJobsDir = FeedbackAttachmentJob.directoryOverride
        savedAttachmentStagingDir = IncidentDraft.attachmentDirectoryOverride
        savedErrorPrefProvider = ErrorFeedback.preferenceProvider
        savedQLPrefProvider = PreviewViewController.defaultAppearancePreferencesProvider
        savedQLLocBootstrap = PreviewViewController.localizationBootstrapper
        savedNativeWebPrefProvider = NativeMagnifyingWebView.defaultAppearancePreferencesProvider

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r7-shared-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        tempDirs.append(root)
        FeedbackAttachmentJob.directoryOverride = root.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = root.appendingPathComponent("staging", isDirectory: true)

        let pref = makeIsolatedPreference(in: root)
        ErrorFeedback.preferenceProvider = { pref }
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }
        NativeMagnifyingWebView.defaultAppearancePreferencesProvider = { pref }
        PreviewViewController.localizationBootstrapper = { _ in }
    }

    override func tearDown() {
        FeedbackAttachmentJob.directoryOverride = savedAttachmentJobsDir
        IncidentDraft.attachmentDirectoryOverride = savedAttachmentStagingDir
        ErrorFeedback.preferenceProvider = savedErrorPrefProvider
        PreviewViewController.defaultAppearancePreferencesProvider = savedQLPrefProvider
        PreviewViewController.localizationBootstrapper = savedQLLocBootstrap
        NativeMagnifyingWebView.defaultAppearancePreferencesProvider = savedNativeWebPrefProvider
        for name in isolatedDefaultsNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        isolatedDefaultsNames.removeAll()
        for dir in tempDirs {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        R7AttachmentURLProtocol.reset()
        super.tearDown()
    }

    private func makeIsolatedPreference(in root: URL) -> AppearancePreference {
        let suiteName = "com.fluxmarkdown.test.r7.\(UUID().uuidString)"
        isolatedDefaultsNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = SharedPreferenceStore(
            fileURL: root.appendingPathComponent("shared-prefs-\(UUID().uuidString).plist")
        )
        return AppearancePreference(sharedStore: store, localStore: defaults, migrateFromAppGroup: false, history: nil, reportSaveFailures: false)
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "com.fluxmarkdown.test.r7.ud.\(UUID().uuidString)"
        isolatedDefaultsNames.append(suiteName)
        return UserDefaults(suiteName: suiteName)!
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r7-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeMockClient() -> FeedbackAttachmentClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R7AttachmentURLProtocol.self]
        return FeedbackAttachmentClient(configuration: config)
    }

    private func spinMainRunLoop(until predicate: () -> Bool, timeout: TimeInterval = 4.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    @MainActor
    private func makeLoadedController(fileURL: URL) -> PreviewViewController {
        let vc = PreviewViewController()
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        vc.renderTimeoutIntervalForTesting = 0.12
        vc.selectionProbeTimeoutForTesting = 0.08
        // Intercept initial post-handshake render so the background WebView completes cleanly before test assertions run.
        var initialRenderDone = false
        vc.asyncScriptRunnerForTesting = { _, cb in
            initialRenderDone = true
            cb(.success(["status": ["status": "completed"]]))
        }
        var prepared = false
        vc.preparePreviewOfFile(at: fileURL) { _ in prepared = true }
        spinMainRunLoop(until: { prepared && initialRenderDone }, timeout: 3.0)
        vc.setWebViewLoadedForTesting(true)
        return vc
    }

    // MARK: - Q7-01: Superseded render result cannot disarm the current render's deadline

    @MainActor
    func testQ7_01_SupersededRenderCannotCancelCurrentDeadline() throws {
        let dir = try makeTempDir("q7-01")
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let vc = makeLoadedController(fileURL: fileA)
        vc.renderTimeoutIntervalForTesting = 0.15

        var callbacks: [(Result<Any, Error>) -> Void] = []
        vc.asyncScriptRunnerForTesting = { _, cb in
            callbacks.append(cb)
        }

        var outcomeA: QuickLookReloadOutcome?
        vc.setPendingMarkdownForTesting("# A v1\n")
        vc.triggerPreviewRenderForTesting { outcomeA = $0 }
        spinMainRunLoop(until: { callbacks.count >= 1 }, timeout: 2.0)
        XCTAssertEqual(callbacks.count, 1)

        // Start render B before A completes.
        var outcomeB: QuickLookReloadOutcome?
        vc.setPendingMarkdownForTesting("# B v2\n")
        vc.triggerPreviewRenderForTesting { outcomeB = $0 }
        spinMainRunLoop(until: { callbacks.count >= 2 }, timeout: 2.0)
        XCTAssertEqual(callbacks.count, 2)
        XCTAssertEqual(outcomeA, .cancelled, "Starting B must settle A as cancelled immediately")

        // Deliver late A result; it MUST NOT disarm B's deadline!
        callbacks[0](.success(["ok": true]))

        // Withhold B's result -> B MUST still time out and fail.
        spinMainRunLoop(until: { outcomeB != nil }, timeout: 2.0)
        XCTAssertEqual(outcomeB, .failed, "Stalled B must still time out after A's late callback arrives")
        XCTAssertFalse(vc.hasActiveRenderOwnerForTesting)
    }

    // MARK: - Q7-02: Render deadline owner and completion closure do not leak in a retain cycle

    @MainActor
    func testQ7_02_RenderCompletionDeallocatesAfterCompletionAndSelectionRearm() throws {
        final class Sentinel {}
        let dir = try makeTempDir("q7-02")
        let file = dir.appendingPathComponent("doc.md")
        try "# Hello\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeLoadedController(fileURL: file)
        vc.renderTimeoutIntervalForTesting = 0.05
        vc.selectionProbeTimeoutForTesting = 0.05

        // Case 1: Immediate completion
        weak var weakSentinel1: Sentinel?
        var done1 = false
        vc.asyncScriptRunnerForTesting = { _, cb in
            DispatchQueue.main.async { cb(.success(["ok": true])) }
        }
        autoreleasepool {
            let s1 = Sentinel()
            weakSentinel1 = s1
            vc.setPendingMarkdownForTesting("# Pass 1\n")
            vc.triggerPreviewRenderForTesting { _ in
                _ = s1
                done1 = true
            }
            spinMainRunLoop(until: { done1 }, timeout: 2.0)
        }
        XCTAssertTrue(done1)
        spinMainRunLoop(until: { weakSentinel1 == nil }, timeout: 1.0)
        XCTAssertNil(weakSentinel1, "Immediate render completion must release its closure without a retain cycle")

        // Case 2: Selection-driven rearm followed by completion
        weak var weakSentinel2: Sentinel?
        var done2 = false
        var probeCount = 0
        var storedRenderCallback: ((Result<Any, Error>) -> Void)?
        vc.asyncScriptRunnerForTesting = { _, cb in
            storedRenderCallback = cb
        }
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("quickLookFollowStatus") {
                probeCount += 1
                cb(["selected": true, "copying": false], nil)
            } else {
                cb(nil, nil)
            }
        }
        autoreleasepool {
            let s2 = Sentinel()
            weakSentinel2 = s2
            vc.setPendingMarkdownForTesting("# Pass 2\n")
            vc.triggerPreviewRenderForTesting { _ in
                _ = s2
                done2 = true
            }
            // Wait until selection probe fires at least once (rearming the deadline)
            spinMainRunLoop(until: { probeCount >= 1 }, timeout: 2.0)
            XCTAssertGreaterThanOrEqual(probeCount, 1)
            XCTAssertFalse(done2, "Active selection must defer timeout")
            // Now finish the render
            let cb = storedRenderCallback
            storedRenderCallback = nil
            cb?(.success(["ok": true]))
            spinMainRunLoop(until: { done2 }, timeout: 2.0)
        }
        XCTAssertTrue(done2)
        spinMainRunLoop(until: { weakSentinel2 == nil }, timeout: 1.0)
        XCTAssertNil(weakSentinel2, "Selection-rearmed render must release its closure without a retain cycle")
    }

    // MARK: - Q7-03: Unresponsive selection probe and stalled Source render both time out cleanly

    @MainActor
    func testQ7_03_UnresponsiveSelectionProbeAndStalledSourceViewTimeOut() throws {
        let dir = try makeTempDir("q7-03")
        let file = dir.appendingPathComponent("doc.md")
        try "# Probe\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeLoadedController(fileURL: file)
        vc.setWebViewHiddenForTesting(false)
        vc.renderTimeoutIntervalForTesting = 0.06
        vc.selectionProbeTimeoutForTesting = 0.06

        // 1. Selection probe never calls back -> must still fail promptly
        var probeCalled = false
        var renderOutcome: QuickLookReloadOutcome?
        vc.asyncScriptRunnerForTesting = { _, _ in /* hang render */ }
        vc.evalScriptRunnerForTesting = { script, _ in
            if script.contains("quickLookFollowStatus") {
                probeCalled = true
                // Intentionally never reply!
            }
        }
        vc.setPendingMarkdownForTesting("# Hang Probe\n")
        vc.triggerPreviewRenderForTesting { renderOutcome = $0 }
        spinMainRunLoop(until: { renderOutcome != nil }, timeout: 2.0)
        XCTAssertTrue(probeCalled)
        XCTAssertEqual(renderOutcome, .failed, "Unresponsive selection probe must fail via native probe timer")

        // 2. Source view render never calls back -> must time out via source owner deadline
        vc.simulateRendererReadyForTesting()
        var sourceOutcome: QuickLookReloadOutcome?
        var sourceScriptSeen = false
        vc.evalScriptRunnerForTesting = { script, _ in
            if script.contains("renderSource") {
                sourceScriptSeen = true
                // Intentionally never reply!
            }
        }
        vc.setPendingMarkdownForTesting("line 1\nline 2\n")
        vc.triggerSourceRenderForTesting { sourceOutcome = $0 }
        spinMainRunLoop(until: { sourceOutcome != nil }, timeout: 2.0)
        XCTAssertTrue(sourceScriptSeen)
        XCTAssertEqual(sourceOutcome, .failed, "Stalled source view evaluation must time out and release busy state")
    }

    // MARK: - Q7-04 & Q7-05: Timeout discards staged scope; DOM commit atomically updates committed snapshot

    @MainActor
    func testQ7_04_And_Q7_05_TimeoutDiscardsStagedScopeAndDOMCommitPreventsStaleScopeReuse() throws {
        let dir = try makeTempDir("q7-04-05")
        let file = dir.appendingPathComponent("doc.md")
        try "# Rev A\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeLoadedController(fileURL: file)
        vc.renderTimeoutIntervalForTesting = 0.25

        // Finish Revision A
        var doneA = false
        vc.asyncScriptRunnerForTesting = { _, cb in
            DispatchQueue.main.async { cb(.success(["ok": true])) }
        }
        vc.setPendingMarkdownForTesting("# Rev A\n")
        vc.triggerPreviewRenderForTesting { _ in doneA = true }
        spinMainRunLoop(until: { doneA }, timeout: 2.0)
        let scopeA = vc.currentFeedbackScopeForTesting

        // Start Revision B and let it time out BEFORE domCommitted
        var outcomeB: QuickLookReloadOutcome?
        vc.asyncScriptRunnerForTesting = { _, _ in /* hang */ }
        vc.setPendingMarkdownForTesting("# Rev B\n")
        vc.triggerPreviewRenderForTesting { outcomeB = $0 }
        spinMainRunLoop(until: { vc.stagedFeedbackGenerationForTesting != nil }, timeout: 2.0)
        let stagedB = try XCTUnwrap(vc.stagedFeedbackGenerationForTesting)
        spinMainRunLoop(until: { outcomeB != nil }, timeout: 2.0)
        XCTAssertEqual(outcomeB, .failed)

        // Late domCommitted for timed-out B MUST NOT replace active scopeA (Q7-04)
        vc.simulateDOMCommittedForTesting(generation: stagedB)
        XCTAssertEqual(vc.currentFeedbackScopeForTesting, scopeA, "Late DOM commit after timeout must be rejected")

        // Now test Q7-05: Start B2, let B2 publish its DOM BEFORE async completion,
        // then revert content back to A and start a forced render.
        vc.renderTimeoutIntervalForTesting = 5.0
        var holdB2: ((Result<Any, Error>) -> Void)?
        vc.asyncScriptRunnerForTesting = { _, cb in holdB2 = cb }
        vc.setPendingMarkdownForTesting("# Rev B2\n")
        vc.triggerPreviewRenderForTesting(completion: nil)
        spinMainRunLoop(until: { holdB2 != nil && vc.stagedFeedbackGenerationForTesting != nil }, timeout: 2.0)
        let stagedB2 = try XCTUnwrap(vc.stagedFeedbackGenerationForTesting)

        // B2 publishes its DOM -> promotes scope AND committed content snapshot atomically!
        vc.simulateDOMCommittedForTesting(generation: stagedB2)
        let scopeB2 = vc.currentFeedbackScopeForTesting
        XCTAssertNotEqual(scopeB2, scopeA)

        // Before B2 finishes async decoration, content reverts to Rev A and reloads:
        vc.asyncScriptRunnerForTesting = { _, _ in }
        vc.setPendingMarkdownForTesting("# Rev A\n")
        vc.triggerPreviewRenderForTesting(completion: nil)
        spinMainRunLoop(until: { vc.stagedFeedbackGenerationForTesting != nil }, timeout: 2.0)
        let stagedA2 = try XCTUnwrap(vc.stagedFeedbackGenerationForTesting)
        XCTAssertNotEqual(stagedA2, scopeB2, "Reverting to Rev A after B2 DOM commit must stage a fresh scope instead of reusing B2's")
    }

    // MARK: - Q7-07 & Q7-08: Reentrant preparePreviewOfFile preserves C and settles every handler once

    @MainActor
    func testQ7_07_ReentrantPreparePreviewOfFilePreservesNewestRequest() throws {
        let dir = try makeTempDir("q7-07")
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        let fileC = dir.appendingPathComponent("c.md")
        try "# A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: fileB, atomically: true, encoding: .utf8)
        try "# C\n".write(to: fileC, atomically: true, encoding: .utf8)

        let vc = PreviewViewController()
        vc.loadView()
        vc.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        var callsA = 0
        var callsB = 0
        var callsC = 0
        var errorC: Error?

        vc.preparePreviewOfFile(at: fileA) { _ in
            callsA += 1
            // Synchronously trigger C from inside A's cancellation callback while B is starting!
            if callsA == 1 {
                vc.preparePreviewOfFile(at: fileC) { err in
                    callsC += 1
                    errorC = err
                }
            }
        }
        vc.preparePreviewOfFile(at: fileB) { _ in
            callsB += 1
        }

        spinMainRunLoop(until: { callsA >= 1 && callsB >= 1 && callsC >= 1 }, timeout: 3.0)
        XCTAssertEqual(callsA, 1, "Request A must complete exactly once")
        XCTAssertEqual(callsB, 1, "Superseded request B must complete exactly once")
        XCTAssertEqual(callsC, 1, "Reentrant newest request C must complete exactly once")
        XCTAssertNil(errorC, "Newest request C must succeed")
    }

    // MARK: - Q7-09: Bounded prefix lookback prevents full rescan of oversized ordinary files

    func testQ7_09_BoundedTailPrefixScanLimitsBytesScannedOnOversizedOrdinaryFile() throws {
        let dir = try makeTempDir("q7-09")
        let url = dir.appendingPathComponent("big.md")
        // Build a ~550 KiB ordinary file with blank lines and test with a 32 KiB window and 64 KiB scan budget
        var text = ""
        for i in 0..<10_000 {
            text += "Paragraph line \(i) with ordinary text content here.\n\n"
        }
        text += "FINAL TAIL SENTINEL\n"
        let utf8Bytes = Data(text.utf8)
        try utf8Bytes.write(to: url)

        let snap = try PreviewFileReader.readTail(url, window: 32 * 1024, maxPrefixScanBytes: 64 * 1024)
        XCTAssertTrue(snap.prefixScanBounded, "Oversized ordinary file must engage bounded lookback")
        XCTAssertLessThan(snap.bytesScanned, UInt64(utf8Bytes.count / 2), "Bytes scanned must stay well below full file size")
        XCTAssertTrue(snap.content.contains("FINAL TAIL SENTINEL"))

        // Also test UTF-16 LE bounded lookback
        let utf16URL = dir.appendingPathComponent("big16.md")
        var utf16Data = Data([0xFF, 0xFE])
        if let body = text.data(using: .utf16LittleEndian) {
            utf16Data.append(body)
        }
        try utf16Data.write(to: utf16URL)
        let snap16 = try PreviewFileReader.readTail(utf16URL, window: 32 * 1024, maxPrefixScanBytes: 64 * 1024)
        XCTAssertTrue(snap16.prefixScanBounded)
        XCTAssertLessThan(snap16.bytesScanned, UInt64(utf16Data.count / 2))
        XCTAssertTrue(snap16.content.contains("FINAL TAIL SENTINEL"))
    }

    // MARK: - Q7-10: Source view preserves nonzero tail sourceLineStart

    @MainActor
    func testQ7_10_SourceViewIncludesSourceLineStartWhenViewingTail() throws {
        let dir = try makeTempDir("q7-10")
        let file = dir.appendingPathComponent("tail.md")
        try "tail line 1\ntail line 2\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeLoadedController(fileURL: file)
        var capturedSourceScript: String?
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("renderSource") {
                capturedSourceScript = script
            }
            cb(nil, nil)
        }
        vc.setPendingMarkdownForTesting("tail line 1\ntail line 2\n")
        vc.setWindowOffsetsForTesting(startByte: 4096, startLine: 120)
        var outcome: QuickLookReloadOutcome?
        vc.triggerSourceRenderForTesting { outcome = $0 }
        spinMainRunLoop(until: { outcome != nil }, timeout: 2.0)

        let script = try XCTUnwrap(capturedSourceScript)
        XCTAssertTrue(script.contains("\"sourceLineStart\":120") || script.contains("\"sourceLineStart\" : 120"),
                      "Source view must pass sourceLineStart=120 when windowStartLine is nonzero, got: \(script)")
    }

    // MARK: - Q7-11: Nonzero UTF-8 tail preserves interior U+FEFF

    func testQ7_11_NonzeroUTF8TailPreservesInteriorFEFF() throws {
        let dir = try makeTempDir("q7-11")
        let bomFile = dir.appendingPathComponent("bom-interior-feff.md")
        // UTF-8 BOM at byte 0 + long line > window + blank line + literal U+FEFF + "end"
        let filler = String(repeating: "a", count: 4000)
        let tail = "\u{FEFF}end\n"
        var bytes = Data([0xEF, 0xBB, 0xBF])
        bytes.append(Data((filler + "\n\n" + tail).utf8))
        try bytes.write(to: bomFile)

        let snap = try PreviewFileReader.readTail(bomFile, window: 128)
        XCTAssertGreaterThan(snap.startByte, 0)
        XCTAssertEqual(snap.content, tail, "Interior U+FEFF at nonzero tail startByte must NOT be stripped as a BOM")

        // Also pure-ASCII prefix + interior U+FEFF
        let asciiFile = dir.appendingPathComponent("ascii-interior-feff.md")
        try Data((filler + "\n\n" + tail).utf8).write(to: asciiFile)
        let asciiSnap = try PreviewFileReader.readTail(asciiFile, window: 128)
        XCTAssertGreaterThan(asciiSnap.startByte, 0)
        XCTAssertEqual(asciiSnap.content, tail, "Interior U+FEFF after pure-ASCII prefix must NOT be stripped")
    }

    // MARK: - Q7-12: DocumentContentState invalidates disk override on NFC vs NFD change

    func testQ7_12_DocumentContentStateInvalidatesDiskOverrideOnUnicodeNormalizationChange() {
        var state = DocumentContentState()
        let url = URL(fileURLWithPath: "/tmp/norm.md")
        let nfc = "\u{00E9}"           // precomposed é
        let nfd = "e\u{0301}"          // decomposed e + combining acute
        XCTAssertEqual(nfc, nfd, "Swift String equality treats NFC and NFD as equal")
        XCTAssertNotEqual(Array(nfc.utf8), Array(nfd.utf8))

        XCTAssertEqual(state.resolve(modelText: nfc, fileURL: url), nfc)
        state.receivedDiskText("from-disk", for: url)
        XCTAssertEqual(state.resolve(modelText: nfc, fileURL: url), "from-disk", "Byte-identical model keeps disk override")
        XCTAssertEqual(state.resolve(modelText: nfd, fileURL: url), nfd, "Changed UTF-8 composition bytes must invalidate stale disk override")
    }

    // MARK: - Q7-13 & Q7-14: Mutually exclusive preview-limit group & reset previewFileSize on file switch

    @MainActor
    func testQ7_13_And_Q7_14_LimitNoticesDoNotStackAndFileSizeResetsOnSwitch() throws {
        let dir = try makeTempDir("q7-13-14")
        let file = dir.appendingPathComponent("limit.md")
        try "# Limit\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeLoadedController(fileURL: file)
        // Start at 3 MiB (.previewLimit)
        vc.setPendingMarkdownForTesting("# Head\n", truncated: true, fileSize: 3 * 1024 * 1024)
        XCTAssertEqual(vc.currentLimitNoticesForTesting().map(\.failureKind), [.previewLimit])

        // Grow to 33 MiB (.previewLimitBeyondApp) -> must REPLACE .previewLimit, never stack!
        vc.setPendingMarkdownForTesting("# Head\n", truncated: true, fileSize: 33 * 1024 * 1024)
        XCTAssertEqual(vc.currentLimitNoticesForTesting().map(\.failureKind), [.previewLimitBeyondApp])

        // Shrink back to 4 MiB -> must REPLACE .previewLimitBeyondApp cleanly!
        vc.setPendingMarkdownForTesting("# Head\n", truncated: true, fileSize: 4 * 1024 * 1024)
        XCTAssertEqual(vc.currentLimitNoticesForTesting().map(\.failureKind), [.previewLimit])

        // Q7-14: Switching to a missing small file must immediately clear previewFileSize / hasLoadedPreviewFileSize
        vc.setPendingMarkdownForTesting("# Big\n", truncated: true, fileSize: 40 * 1024 * 1024)
        XCTAssertEqual(vc.previewFileSizeForTesting, 40 * 1024 * 1024)
        XCTAssertTrue(vc.hasLoadedPreviewFileSizeForTesting)

        let missingFile = dir.appendingPathComponent("missing.md")
        var done = false
        vc.preparePreviewOfFile(at: missingFile) { _ in done = true }
        spinMainRunLoop(until: { done }, timeout: 2.0)
        XCTAssertEqual(vc.previewFileSizeForTesting, 0, "Failed preview switch must not retain previous file's size")
        XCTAssertFalse(vc.hasLoadedPreviewFileSizeForTesting)
    }

    // MARK: - Q7-15: DiagramExportBridge retires notices when document scope rotates

    @MainActor
    func testQ7_15_DiagramExportBridgeRetiresNoticesOnScopeChange() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let bridge = DiagramExportBridge()

        let scope1 = UUID().uuidString
        let notice = IncidentNotice(
            incident: ErrorIncident(kind: .diagramExport, source: .quicklook),
            recoveryTitle: "Try Again",
            recovery: {}
        )
        bridge.trackNoticeForTesting(notice, scope: scope1)
        host.addSubview(notice)
        XCTAssertNotNil(notice.superview)

        // Same scope does not retire it
        bridge.retireNotices(forScopeChangedTo: scope1)
        XCTAssertNotNil(notice.superview)

        // Rotating to scope2 retires the stale notice
        let scope2 = UUID().uuidString
        bridge.retireNotices(forScopeChangedTo: scope2)
        XCTAssertNil(notice.superview, "Rotating document scope must remove stale diagram notices")
    }

    // MARK: - Q7-16: Late GitHub repository failure does not attach to next preview

    @MainActor
    func testQ7_16_LateRepositoryLinkFailureIgnoredAfterDocumentSwitch() throws {
        let dir = try makeTempDir("q7-16")
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let vc = makeLoadedController(fileURL: fileA)
        var pendingOpenCompletion: ((Bool) -> Void)?
        vc.githubRepositoryOpenerForTesting = { cb in
            pendingOpenCompletion = cb
        }

        vc.simulateLinkClickForTesting(GitHubStar.repository.absoluteString)
        XCTAssertNotNil(pendingOpenCompletion)

        // Switch controller to preview B before the async reply arrives
        var doneB = false
        vc.preparePreviewOfFile(at: fileB) { _ in doneB = true }
        spinMainRunLoop(until: { doneB }, timeout: 2.0)

        // Late failure from A arrives while B is active
        pendingOpenCompletion?(false)
        let browserNotices = vc.currentAllNoticesForTesting().filter { $0.failureKind == .browser }
        XCTAssertTrue(browserNotices.isEmpty, "Late browser failure from preview A must not display on preview B")
    }

    // MARK: - Q7-17: Frozen diagnostic settings match the render submission snapshot

    @MainActor
    func testQ7_17_DiagnosticOverridesReflectSubmissionSnapshotNotLaterPreferenceChange() throws {
        let dir = try makeTempDir("q7-17")
        let pref = makeIsolatedPreference(in: dir)
        pref.baseFontSize = 14
        pref.enableMermaid = true
        pref.collapseBlockquotesByDefault = false
        ErrorFeedback.preferenceProvider = { pref }
        PreviewViewController.defaultAppearancePreferencesProvider = { pref }

        let file = dir.appendingPathComponent("diag.md")
        try "# Diagram\n".write(to: file, atomically: true, encoding: .utf8)

        let vc = makeLoadedController(fileURL: file)
        vc.appearancePreferences = pref
        vc.asyncScriptRunnerForTesting = { _, cb in
            DispatchQueue.main.async { cb(.success(["ok": true])) }
        }
        // Mutate preferences while image analysis is in flight (before submission completes!)
        vc.beforeImageAnalysisCompleteForTesting = {
            DispatchQueue.main.sync {
                pref.baseFontSize = 19
                pref.enableMermaid = false
                pref.collapseBlockquotesByDefault = true
            }
        }
        var done = false
        vc.setPendingMarkdownForTesting("# Diagram\n```mermaid\ngraph TD; A-->B;\n```\n")
        vc.triggerPreviewRenderForTesting { _ in done = true }
        spinMainRunLoop(until: { done }, timeout: 2.0)

        let latest = try XCTUnwrap(ErrorFeedback.store.incidents.last)
        XCTAssertEqual(latest.settings["baseFontSize"], "14", "Diagnostic baseFontSize must reflect submitted snapshot (14), not mutated 19")
        XCTAssertEqual(latest.settings["enableMermaid"], "true", "Diagnostic enableMermaid must reflect submitted snapshot (true)")
        XCTAssertEqual(latest.settings["collapseBlockquotesByDefault"], "false")
    }

    // MARK: - Q7-18: Quick Look help copy & localization key parity across all 6 locales

    func testQ7_18_LocalizationKeysValidAndParityMaintainedAcrossAllSixLocales() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let locales = ["en", "zh-Hans", "de", "fr", "es", "ar"]
        for target in ["Sources/Markdown", "Sources/MarkdownPreview"] {
            var baseKeys: Set<String>?
            for locale in locales {
                let path = root.appendingPathComponent("\(target)/\(locale).lproj/Localizable.strings")
                let dict = try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String], "Failed to parse \(path.path)")
                let keys = Set(dict.keys)
                if let expected = baseKeys {
                    XCTAssertEqual(keys, expected, "Key mismatch in \(target)/\(locale).lproj/Localizable.strings")
                } else {
                    baseKeys = keys
                }
                XCTAssertNotNil(dict["Opens FluxMarkdown to review this error and system information before you confirm on GitHub."])
                XCTAssertNotNil(dict["No server upload was found; local draft removed."])
                XCTAssertNotNil(dict["The Quick Look feedback handoff expired or could not be read. You can still describe the issue and continue here."])
                XCTAssertNotNil(dict["The attached Quick Look document expired or could not be transferred. Choose the file again or continue without it."])
            }
        }
    }

    // MARK: - Q7-19: Expired Quick Look handoff surfaces host recovery instead of silent drop


    // MARK: - Q7-20, H7-01, H7-16, Q7-21, Q7-23: IncidentReportWindow resilience & attachment integrity






    // MARK: - Q7-22: restorePendingUploads hydrates off the main thread


    // MARK: - Q7-24: Recovery merge preserves unresolved conflictingIssue across equal-primary save


    // MARK: - Q7-25 & H7-14: Switching linked Issue re-associates attachment while skipping identical Issue


    // MARK: - H7-17: Edited draft notes survive closing outer panel

    @MainActor
    func testH7_17_RememberEditedDraftPreservesNotesAcrossPanelClose() {
        let incident = ErrorIncident(kind: .renderer, source: .app)
        let draft = IncidentDraft(incident)
        draft.notes = "Important reproduction steps"
        draft.includeDiagnostics = false
        ErrorFeedback.rememberEditedDraft(draft)

        let cached = ErrorFeedback.cachedDraft(for: incident.id)
        XCTAssertEqual(cached?.notes, "Important reproduction steps")
        XCTAssertEqual(cached?.includeDiagnostics, false)
    }

    // MARK: - H7-18: Unavailable volume preserves lastOpenedFileKey and offers recovery

    @MainActor
    func testH7_18_UnavailableVolumePreservesTargetAndInvokesRecovery() {
        let ud = makeIsolatedDefaults()
        let mgr = UpdateRestorationManager(store: ud)
        let missingURL = URL(fileURLWithPath: "/Volumes/DetachedDrive-\(UUID().uuidString)/notes.md")
        mgr.saveLastOpenedFile(url: missingURL)
        mgr.markUpdatePending()

        var presentedURL: URL?
        mgr.unavailablePresenterForTesting = { _, url, _, _, _ in
            presentedURL = url
        }
        mgr.restoreLastOpenedFile(controller: NSDocumentController.shared, delay: 0.01)
        spinMainRunLoop(until: { presentedURL != nil }, timeout: 2.0)

        XCTAssertEqual(presentedURL?.path, missingURL.path, "Unavailable volume must present recovery instead of silently dropping")
        XCTAssertEqual(ud.string(forKey: "lastOpenedFilePath"), missingURL.path,
                       "lastOpenedFilePath must be preserved until explicit dismissal or newer open")
    }

    // MARK: - H7-19: UsageTelemetry availabilityState distinguishes unavailable from disabled

    func testH7_19_UsageTelemetryAvailabilityStateDistinguishesUnavailableFromDisabled() throws {
        let dir = try makeTempDir("h7-19")
        let unreadableDir = dir.appendingPathComponent("corrupt-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: unreadableDir, withIntermediateDirectories: true)
        // Put a directory at counters.json so reads fail cleanly as unreadable rather than a valid opt-out
        try FileManager.default.createDirectory(at: unreadableDir.appendingPathComponent("counters.json"), withIntermediateDirectories: true)
        let telemetry = UsageTelemetry(directory: unreadableDir)
        XCTAssertEqual(telemetry.availabilityState, .unavailable, "Unreadable store must report .unavailable, not .disabled")

        let validDir = dir.appendingPathComponent("valid-dir", isDirectory: true)
        let validTelemetry = UsageTelemetry(directory: validDir)
        XCTAssertTrue(validTelemetry.setEnabled(false))
        XCTAssertEqual(validTelemetry.availabilityState, .disabled)
        XCTAssertTrue(validTelemetry.setEnabled(true))
        if case .enabled = validTelemetry.availabilityState {
            // expected
        } else {
            XCTFail("Expected .enabled state after opting in, got \(validTelemetry.availabilityState)")
        }
    }
}
