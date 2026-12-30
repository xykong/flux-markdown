import AppKit
import Darwin
import Foundation
import WebKit
import XCTest

private final class QS40AttachmentURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) -> Result<(Int, Data), Error>)?

    static func setHandler(_ handler: ((URLRequest) -> Result<(Int, Data), Error>)?) {
        lock.lock()
        _handler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler: ((URLRequest) -> Result<(Int, Data), Error>)? = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return Self._handler
        }()
        let result = handler?(request) ?? .success((404, Data()))
        switch result {
        case .success(let (code, data)):
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: code,
                httpVersion: nil,
                headerFields: [:]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let err):
            client?.urlProtocol(self, didFailWithError: err)
        }
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 40 Wave R40-2 (Quick Look Extension & Shared Core: F-01..F-16).
final class Round40SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r40-shared")
        QS40AttachmentURLProtocol.setHandler(nil)
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.supplementProvider = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: PreviewViewController.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
    }

    override func tearDown() {
        QS40AttachmentURLProtocol.setHandler(nil)
        for win in openedWindows {
            win.window?.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        PrivateFileWriter.beforeReplaceExchangeHookForTesting = nil
        PrivateFileWriter.rollbackSwapHookForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = nil
        PrivateFileWriter.afterPublishBeforeRevisionVerifyHookForTesting = nil
        PrivateFileWriter.forceAtomicExchangeUnsupportedForTesting = false
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.lstatRevisionProviderForTesting = nil
        ErrorFeedback.followRepliesEnabled = nil
        ErrorFeedback.supplementProvider = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func makeClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [QS40AttachmentURLProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    private func makeIncident(kind: FailureKind = .mermaid) -> ErrorIncident {
        ErrorIncident(
            kind: kind,
            source: .app,
            phase: .failed,
            environment: ["appVersion": "1.99.999", "macOS": "15.0"],
            settings: [:]
        )
    }

    private func makeReceipt(id: String, bytes: Data, visibility: String = "private") -> FeedbackAttachmentReceipt {
        let sha = FeedbackAttachmentClient.digest(bytes)
        return FeedbackAttachmentReceipt(
            id: id,
            url: visibility == "public" ? URL(string: "https://t.xykong.cc/feedback/files/\(id).zip") : nil,
            size: bytes.count,
            sha256: sha,
            delete_token: String(repeating: "d", count: 64),
            expires_at: Int(Date().addingTimeInterval(3600).timeIntervalSince1970),
            visibility: visibility,
            schema_version: 2
        )
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    // MARK: - F-01 (P0): Conflict rollback must not delete a second writer's in-place save

    func testF01_ConflictRollbackPreservesSecondWriterInPlaceSave() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("f01", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent("export.html")
        let dataA = Data("original-A-content".utf8)
        let dataB = Data("concurrent-B-rename".utf8)
        let exportBytes = Data("EXPORT-1234567890".utf8)
        let dataC = Data("WRITER-C-INPLACE!".utf8) // exact same byte length as exportBytes!
        XCTAssertEqual(exportBytes.count, dataC.count)

        try dataA.write(to: dest)
        let approvedA = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: dest))

        PrivateFileWriter.beforeReplaceExchangeHookForTesting = { target in
            let tmpB = dir.appendingPathComponent("tmp-b")
            try? dataB.write(to: tmpB)
            _ = try? FileManager.default.replaceItemAt(target, withItemAt: tmpB)
        }
        PrivateFileWriter.rollbackSwapHookForTesting = { _, target in
            // Writer 2 modifies `target` (our export inode) IN PLACE before rollback swap runs!
            let fd = Darwin.open(target.path, O_WRONLY)
            if fd >= 0 {
                _ = dataC.withUnsafeBytes { raw in
                    Darwin.pwrite(fd, raw.baseAddress, dataC.count, 0)
                }
                Darwin.close(fd)
            }
            return nil // let the real RENAME_SWAP run!
        }

        XCTAssertThrowsError(
            try PrivateFileWriter.writeAtomicWithExpectation(
                exportBytes,
                to: dest,
                expectation: .replaceExisting(approvedA),
                verifyWrittenBytes: true
            )
        ) { err in
            guard case .destinationChangedPreservingFile(let url, let isHidden) = (err as? DestinationPublicationError) else {
                XCTFail("Expected structured preserved conflict error, got \(err)")
                return
            }
            XCTAssertFalse(isHidden)
            XCTAssertEqual(url, PrivateFileWriter.lastPreservedConflictURLForTesting)
            XCTAssertFalse(err.localizedDescription.contains(url.path), "Diagnostics must never leak local preserved paths")
        }

        // B MUST be restored at destination, AND C MUST be preserved in a sibling conflict file!
        XCTAssertEqual(try Data(contentsOf: dest), dataB)
        let preservedURL = try XCTUnwrap(PrivateFileWriter.lastPreservedConflictURLForTesting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: preservedURL.path))
        XCTAssertEqual(try Data(contentsOf: preservedURL), dataC)

        // Also test when sibling preservation fails -> staging file itself is preserved (NOT deleted)
        // and surfaced via structured error with isHiddenStaging == true (R41 F-05)!
        let dest2 = dir.appendingPathComponent("export2.html")
        try dataA.write(to: dest2)
        let approvedA2 = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: dest2))
        PrivateFileWriter.lastPreservedConflictURLForTesting = nil
        PrivateFileWriter.preserveDisplacedHookForTesting = { _, _ in false }
        let beforeEntries = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        var hiddenPreservedURL: URL?
        XCTAssertThrowsError(
            try PrivateFileWriter.writeAtomicWithExpectation(
                exportBytes,
                to: dest2,
                expectation: .replaceExisting(approvedA2)
            )
        ) { err in
            guard case .destinationChangedPreservingFile(let url, let isHidden) = (err as? DestinationPublicationError) else {
                XCTFail("Expected structured hidden preserved conflict error, got \(err)")
                return
            }
            XCTAssertTrue(isHidden)
            hiddenPreservedURL = url
            XCTAssertFalse(err.localizedDescription.contains(url.path))
        }
        XCTAssertEqual(try Data(contentsOf: dest2), dataB)
        let afterEntries = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        let newlyPreserved = afterEntries.subtracting(beforeEntries)
        XCTAssertEqual(newlyPreserved.count, 1)
        let survivedPath = dir.appendingPathComponent(try XCTUnwrap(newlyPreserved.first))
        XCTAssertEqual(hiddenPreservedURL, survivedPath)
        XCTAssertEqual(try Data(contentsOf: survivedPath), dataC)
    }

    // MARK: - F-02 (P1): Lost receipt conflict & 404 DELETE recheck protect live replacement R2


    // MARK: - F-03 (P1): Metadata update preserves inline legacy draft when document.txt is unreadable/directory


    // MARK: - F-04 (P1): Interrupted repair leaves staged attachment intact and retryable


    // MARK: - F-05 (P1): Restored report drops auto-generated App version on diagnostics opt-out


    // MARK: - F-06 (P2): Restored Copy/Save never cites a different archive than disk ZIP


    // MARK: - F-07 (P2): Switching back after dropped association settles cleanly; late completion cannot overwrite newer target


    private static func readBodyStream(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        return data
    }

    // MARK: - F-08 (P2): Concurrent discovery preserves ambiguity in BOTH merge orders


    // MARK: - F-09 (P2) & F-15 (P3): Slow probe cannot escape deadline; cancelled tickets do not leak

    func testF09_And_F15_SlowProbeRespectsDeadlineAndCancelledTicketsDoNotAccumulate() {
        let queue = DestinationPublicationQueue()
        queue.expectationCaptureTimeoutForTesting = 0.05
        let target = isolation.rootDirectory.appendingPathComponent("f09-out.html")

        // R41 F-24: Drive expectation deadlines with a deterministic controllable clock and observe
        // actual probe completion and ExpectationBox release instead of sleeping blindly or reading a constant.
        let clockLock = NSLock()
        var virtualNow: TimeInterval = 100.0
        queue.uptimeProviderForTesting = {
            clockLock.lock(); defer { clockLock.unlock() }
            return virtualNow
        }
        func advanceClock(by delta: TimeInterval) {
            clockLock.lock()
            virtualNow += delta
            clockLock.unlock()
        }

        // 1) Late probe: advances virtual clock past the 50 ms budget before returning -> .captureTimedOut!
        let lateDone = expectation(description: "late probe timed out")
        let lateProbeEntered = DispatchSemaphore(value: 0)
        let lateProbeRelease = DispatchSemaphore(value: 0)
        queue.destinationExpectationProviderForTesting = { _ in
            lateProbeEntered.signal()
            _ = lateProbeRelease.wait(timeout: .now() + 2.0)
            return .mustNotExist
        }
        let lateTicket = queue.reserveTicket(for: target)
        XCTAssertEqual(lateProbeEntered.wait(timeout: .now() + 2.0), .success)
        advanceClock(by: 0.11)
        lateProbeRelease.signal()
        let lateDrainDeadline = Date().addingTimeInterval(2.0)
        while queue.activePhysicalExpectationProbeCountForTesting > 0 && Date() < lateDrainDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(queue.activePhysicalExpectationProbeCountForTesting, 0)
        var lateExpectations: [DestinationExpectation] = []
        queue.enqueueConfirmedWriteWithExpectation(ticket: lateTicket, to: target) { _, exp, _, done in
            lateExpectations.append(exp)
            done(.failed, nil)
            lateDone.fulfill()
        }
        wait(for: [lateDone], timeout: 2.0)
        XCTAssertEqual(lateExpectations, [.captureTimedOut])

        // 2) Timely probe: completes while virtual clock is strictly BEFORE deadline (even if enqueue
        //    happens after the deadline later!) -> succeeds with .mustNotExist!
        let timelyDone = expectation(description: "timely probe succeeded")
        let timelyProbeReturned = DispatchSemaphore(value: 0)
        queue.destinationExpectationProviderForTesting = { _ in
            defer { timelyProbeReturned.signal() }
            return .mustNotExist
        }
        let timelyTicket = queue.reserveTicket(for: target)
        XCTAssertEqual(timelyProbeReturned.wait(timeout: .now() + 2.0), .success)
        let timelyDrainDeadline = Date().addingTimeInterval(2.0)
        while queue.activePhysicalExpectationProbeCountForTesting > 0 && Date() < timelyDrainDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(queue.activePhysicalExpectationProbeCountForTesting, 0)
        advanceClock(by: 0.20)
        var timelyExpectations: [DestinationExpectation] = []
        queue.enqueueConfirmedWriteWithExpectation(ticket: timelyTicket, to: target) { _, exp, _, done in
            timelyExpectations.append(exp)
            done(.succeeded, nil)
            timelyDone.fulfill()
        }
        wait(for: [timelyDone], timeout: 2.0)
        XCTAssertEqual(timelyExpectations, [.mustNotExist])

        // 3) Delayed-dispatch & cancellation release: hold sole probe slot while cancelling 25 refused
        //    tickets, then release and verify live ExpectationBox allocations return to baseline!
        queue.maxPhysicalExpectationProbesForTesting = 1
        let blockEntered = DispatchSemaphore(value: 0)
        let blockRelease = DispatchSemaphore(value: 0)
        queue.destinationExpectationProviderForTesting = { _ in
            blockEntered.signal()
            _ = blockRelease.wait(timeout: .now() + 2.0)
            return .mustNotExist
        }
        let baselineBoxes = DestinationPublicationQueue.liveExpectationBoxCountForTesting
        autoreleasepool {
            let blocker = queue.reserveTicket(for: target)
            XCTAssertEqual(blockEntered.wait(timeout: .now() + 2.0), .success)
            for _ in 0..<25 {
                let refused = queue.reserveTicket(for: target)
                queue.cancelTicket(refused)
            }
            blockRelease.signal()
            let probeDrain = Date().addingTimeInterval(2.0)
            while queue.activePhysicalExpectationProbeCountForTesting > 0 && Date() < probeDrain {
                Thread.sleep(forTimeInterval: 0.005)
            }
            queue.cancelTicket(blocker)
        }
        XCTAssertEqual(queue.activePhysicalExpectationProbeCountForTesting, 0)
        XCTAssertEqual(queue.inFlightTicketCountForTesting, 0)
        let boxReleaseDeadline = Date().addingTimeInterval(2.0)
        while DestinationPublicationQueue.liveExpectationBoxCountForTesting > baselineBoxes && Date() < boxReleaseDeadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertEqual(DestinationPublicationQueue.liveExpectationBoxCountForTesting, baselineBoxes,
                       "Cancelled tickets must release their ExpectationBoxes rather than accumulating retained state")
    }

    // MARK: - F-10 (P2): Late file growth cannot hide an in-place prefix rewrite

    func testF10_LateGrowthAfterPrefixRewriteIsDetectedForUTF8AndFixedWidth() throws {
        // UTF-8 case
        let utf8URL = isolation.rootDirectory.appendingPathComponent("f10-utf8.md")
        let initialUTF8 = Data(String(repeating: "A\n", count: 200).utf8)
        try initialUTF8.write(to: utf8URL)

        let rewriteSnap = try PreviewFileReader.readTail(
            utf8URL,
            window: 32,
            beforeFinalTailSeekForTesting: {
                // Overwrite byte 1 ('\n' -> 'X', same width, well outside 64-byte tail overlap).
                let fd = Darwin.open(utf8URL.path, O_WRONLY)
                if fd >= 0 {
                    var replacement: UInt8 = 0x58
                    _ = Darwin.pwrite(fd, &replacement, 1, 1)
                    Darwin.close(fd)
                }
            },
            beforePostReadStabilityCheckForTesting: {
                // Append 1 byte AFTER tail read & size check, right before final stability evaluation!
                if let h = try? FileHandle(forWritingTo: utf8URL) {
                    _ = try? h.seekToEnd()
                    try? h.write(contentsOf: Data("Z".utf8))
                    try? h.close()
                }
            }
        )
        XCTAssertTrue(rewriteSnap.changedDuringRead, "Late growth must NOT hide prefix rewrite")
        XCTAssertTrue(rewriteSnap.tailTruncatedOrReplaced)
        XCTAssertTrue(rewriteSnap.prefixScanBounded)
        XCTAssertEqual(rewriteSnap.startLine, 0)

        // Pure append control (no prefix rewrite) still makes forward progress!
        let pureURL = isolation.rootDirectory.appendingPathComponent("f10-pure.md")
        try initialUTF8.write(to: pureURL)
        let pureSnap = try PreviewFileReader.readTail(
            pureURL,
            window: 32,
            beforePostReadStabilityCheckForTesting: {
                if let h = try? FileHandle(forWritingTo: pureURL) {
                    _ = try? h.seekToEnd()
                    try? h.write(contentsOf: Data("Z".utf8))
                    try? h.close()
                }
            }
        )
        XCTAssertFalse(pureSnap.changedDuringRead)
        XCTAssertFalse(pureSnap.tailTruncatedOrReplaced)
        XCTAssertGreaterThan(pureSnap.startLine, 0)

        // Fixed-width UTF-16LE case
        let utf16URL = isolation.rootDirectory.appendingPathComponent("f10-utf16.md")
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append(try XCTUnwrap(String(repeating: "A\n", count: 200).data(using: .utf16LittleEndian)))
        try utf16Data.write(to: utf16URL)

        let utf16Snap = try PreviewFileReader.readTail(
            utf16URL,
            window: 64,
            beforeFinalTailSeekForTesting: {
                // Overwrite first UTF-16LE '\n' at byte offset 4..5 with 'X' (0x58, 0x00).
                let fd = Darwin.open(utf16URL.path, O_WRONLY)
                if fd >= 0 {
                    var rep: [UInt8] = [0x58, 0x00]
                    _ = Darwin.pwrite(fd, &rep, 2, 4)
                    Darwin.close(fd)
                }
            },
            beforePostReadStabilityCheckForTesting: {
                if let h = try? FileHandle(forWritingTo: utf16URL) {
                    _ = try? h.seekToEnd()
                    try? h.write(contentsOf: Data([0x5A, 0x00]))
                    try? h.close()
                }
            }
        )
        XCTAssertTrue(utf16Snap.changedDuringRead)
        XCTAssertTrue(utf16Snap.tailTruncatedOrReplaced)
        XCTAssertTrue(utf16Snap.prefixScanBounded)
        XCTAssertEqual(utf16Snap.startLine, 0)
    }

    // MARK: - F-11 (P2): Oversized preferences save fails cleanly and preserves existing plist

    func testF11_SharedPreferenceStoreEnforcesSizeCapOnWriteAndPreservesExistingFile() throws {
        let plistURL = isolation.rootDirectory.appendingPathComponent("prefs-f11.plist")
        let store = SharedPreferenceStore(fileURL: plistURL)
        store.set("dark", forKey: "theme")
        XCTAssertTrue(store.synchronize())
        let originalBytes = try Data(contentsOf: plistURL)

        // Store a valid string exceeding the 2 MiB cold-read cap -> synchronize MUST return false!
        let oversized = String(repeating: "A", count: SharedPreferenceStore.maxPreferenceFileBytes + 4096)
        store.set(oversized, forKey: "hugeValue")
        XCTAssertFalse(store.synchronize(), "Oversized preference payload must be rejected before writing")

        // Previous on-disk plist stays intact and readable by a cold store!
        XCTAssertEqual(try Data(contentsOf: plistURL), originalBytes)
        let coldReader = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        XCTAssertEqual(coldReader.string(forKey: "theme"), "dark")
        XCTAssertNil(coldReader.string(forKey: "hugeValue"))

        // Replacing with an under-cap value succeeds and reads back cleanly.
        store.set("small-ok", forKey: "hugeValue")
        XCTAssertTrue(store.synchronize())
        let coldReader2 = SharedPreferenceStore(fileURL: plistURL, alwaysReload: true)
        XCTAssertEqual(coldReader2.string(forKey: "theme"), "dark")
        XCTAssertEqual(coldReader2.string(forKey: "hugeValue"), "small-ok")
    }

    // MARK: - F-12 (P2): Invalid srcset descriptors do not consume Quick Look image budget

    func testF12_InvalidSrcsetDescriptorsAreFilteredBeforeCountingImageBudget() throws {
        XCTAssertFalse(MarkdownImageDataCollector.isValidSrcsetDescriptor("0x"))
        XCTAssertFalse(MarkdownImageDataCollector.isValidSrcsetDescriptor("-1x"))
        XCTAssertFalse(MarkdownImageDataCollector.isValidSrcsetDescriptor("0w"))
        XCTAssertFalse(MarkdownImageDataCollector.isValidSrcsetDescriptor("1x 2x"))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor(""))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor("1x"))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor("1.5x"))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor("1e0x"))
        XCTAssertTrue(MarkdownImageDataCollector.isValidSrcsetDescriptor("400w"))

        let dir = isolation.rootDirectory.appendingPathComponent("f12-images", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Minimal valid 1x1 PNG bytes.
        let tinyPNG = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82,
        ])
        var badEntries: [String] = []
        for idx in 0..<32 {
            let name = "bad-\(idx).png"
            try tinyPNG.write(to: dir.appendingPathComponent(name))
            badEntries.append("\(name) 0x")
        }
        try tinyPNG.write(to: dir.appendingPathComponent("good.png"))
        let docURL = dir.appendingPathComponent("doc.md")
        let md = "<img srcset=\"\(badEntries.joined(separator: ", "))\">\n\n![ok](good.png)\n"
        try md.write(to: docURL, atomically: true, encoding: .utf8)

        let imageData = MarkdownImageDataCollector.collectImageData(from: docURL, content: md)
        XCTAssertNotNil(imageData["good.png"], "Valid Markdown image must not be starved by 32 invalid 0x srcset candidates")
        XCTAssertNil(imageData["bad-0.png"])
    }

    // MARK: - F-13 (P2): Failed Review preserves tracking-only retry overlay


    // MARK: - F-14 (P2): Timed-out preparation cannot mutate an existing journal


    // MARK: - F-16 (P3): Notice tooltip and accessibility help reflect live includeDiagnostics flag


    // MARK: - R40 build_scripts_tests F-10: Quick Look 8 MiB combined image budget boundary (4 MiB + 4 MiB vs +1 byte)

    func testF10_QuickLookImageBudgetAcceptsExact8MiBAndRejects8MiBPlusOneByte() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("ql-img-budget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let docURL = dir.appendingPathComponent("budget.md")

        // Construct valid minimal PNG header + padding to hit exact byte sizes.
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let fourMiB = 4 * 1024 * 1024
        func makePayload(size: Int) -> Data {
            var d = Data(count: size)
            d.replaceSubrange(0..<pngHeader.count, with: pngHeader)
            return d
        }

        let imgA = dir.appendingPathComponent("a.png")
        let imgBExact = dir.appendingPathComponent("b-exact.png")
        let imgBOver = dir.appendingPathComponent("b-over.png")
        try makePayload(size: fourMiB).write(to: imgA)
        try makePayload(size: fourMiB).write(to: imgBExact)
        try makePayload(size: fourMiB + 1).write(to: imgBOver)

        // Exact 8 MiB combined (4 MiB + 4 MiB): BOTH images fit within Quick Look's default 32 / 8 MiB / 8 MiB budget!
        let exactAnalysis = MarkdownImageDataCollector.analyze(
            from: docURL,
            content: "![](a.png)\n![](b-exact.png)\n",
            limits: .default,
            includeInlinePayload: true
        )
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxImageCount, 32)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxImageBytes, 8 * 1024 * 1024)
        XCTAssertEqual(MarkdownImageDataCollector.Limits.default.maxTotalBytes, 8 * 1024 * 1024)
        XCTAssertEqual(exactAnalysis.authorizedResources.count, 2, "Quick Look 8 MiB combined budget must accept two 4 MiB images exactly")
        XCTAssertEqual(exactAnalysis.inlinePayload.assets.count, 2)

        // 8 MiB + 1 byte combined (4 MiB + 4 MiB + 1 byte): second image MUST be omitted due to combined limit!
        let overAnalysis = MarkdownImageDataCollector.analyze(
            from: docURL,
            content: "![](a.png)\n![](b-over.png)\n",
            limits: .default,
            includeInlinePayload: true
        )
        XCTAssertEqual(overAnalysis.authorizedResources.count, 1, "Quick Look 8 MiB combined budget must reject the second image once 8 MiB + 1 byte is reached")
        XCTAssertEqual(overAnalysis.inlinePayload.assets.count, 1)
    }
}
