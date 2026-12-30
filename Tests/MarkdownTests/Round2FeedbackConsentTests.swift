import AppKit
import XCTest

private final class R2AttachmentMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var events: [String] = []
    static var lookupMode: String = "404" // "404", "receipt", "oversize"
    static var storedReceipt: FeedbackAttachmentReceipt?
    static var postCount = 0
    static var oversizeChunksServed = 0

    static func reset() {
        lock.lock()
        events = []
        lookupMode = "404"
        storedReceipt = nil
        postCount = 0
        oversizeChunksServed = 0
        lock.unlock()
    }

    static func currentPostCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return postCount
    }

    static func currentOversizeChunksServed() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return oversizeChunksServed
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "t.xykong.cc"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self.events.append("\(method) \(path)")
        let mode = Self.lookupMode
        let receipt = Self.storedReceipt
        if method == "POST" && path.hasSuffix("/uploads") { Self.postCount += 1 }
        Self.lock.unlock()

        if mode == "oversize" {
            // Stream > 64 KiB without Content-Length (chunked-style) to test streaming cap (S2-27).
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let chunk = Data(repeating: 0x41, count: 32 * 1024)
            for _ in 0..<3 {
                Self.lock.lock()
                Self.oversizeChunksServed += 1
                Self.lock.unlock()
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        var status = 200
        var body = Data()
        if method == "GET" && path.hasSuffix("/uploads") {
            if let receipt, mode == "receipt" {
                body = (try? JSONEncoder().encode(receipt)) ?? Data()
            } else {
                status = 404
            }
        } else if method == "DELETE" {
            Self.lock.lock()
            Self.storedReceipt = nil
            Self.lock.unlock()
            status = 204
        } else {
            status = 500
        }

        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class R2SuspendGitHubProtocol: URLProtocol {
    static let lock = NSLock()
    static var requestCount = 0
    static var sem: DispatchSemaphore?
    static var firstHit: XCTestExpectation?

    static func reset() {
        lock.lock()
        requestCount = 0
        sem = nil
        firstHit = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.github.com"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requestCount += 1
        let count = Self.requestCount
        let s = Self.sem
        let hit = Self.firstHit
        Self.lock.unlock()

        if count == 1 {
            hit?.fulfill()
            if let s {
                DispatchQueue.global().async { [weak self] in
                    _ = s.wait(timeout: .now() + 3)
                    self?.deliverEmpty()
                }
                return
            }
        }
        deliverEmpty()
    }

    private func deliverEmpty() {
        let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("[]".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class Round2FeedbackConsentTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // B8-01 & B8-19: Isolate ErrorFeedback, preference store, job directory, and ZIP staging root.
        isolation = try TestEnvironmentIsolationGuard(label: "r2-consent")
    }

    override func tearDownWithError() throws {
        ErrorFeedback.clearHistory()
        isolation?.tearDown()
        isolation = nil
        try super.tearDownWithError()
    }

    // MARK: - S1-03 / S2-02: Mutated referenced resource between review and Continue makes zero POSTs


    // MARK: - S1-02 / S2-03: Explicit sample selection replaces older full document and refreshes open panel


    // MARK: - S2-04, S2-05, S2-06, S2-07, S2-08, S2-09, S2-27, S2-30, S2-31



    // MARK: - S2-11: Linear FeedbackReproduction reference extraction & single-pass line slicing

    func testFeedbackReproductionReferencesAreLinearOnAdversarialInput() {
        let adversarial = String(repeating: "![unclosed ", count: 3000) + "\n" + String(repeating: "<img alt='x' ", count: 3000) + "\n![ok](real.png)"
        let start = CFAbsoluteTimeGetCurrent()
        let refs = FeedbackReproduction.references(adversarial)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(refs, ["real.png"])
        XCTAssertLessThan(elapsed, 0.5)
    }

    // MARK: - S2-12: Large GitHub Issue bodies compacted cleanly below 8 MiB

    func testFollowUpStateStripsLargeIssueBodiesBelow8MiB() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-issues-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("followup.json")

        var state = FeedbackFollowUpState()
        let hugeBody = String(repeating: "X", count: 65_000)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 1...150 {
            let id = UUID()
            state.register(incident: id, date: baseDate)
            let issue = FeedbackIssue(number: i, title: "Issue #\(i)", body: "Incident: \(id.uuidString)\n" + hugeBody, author: "rep", createdAt: baseDate)
            try state.associate(incident: id, candidates: [issue])
        }
        // 150 * 65 KiB would be ~9.75 MiB if bodies were retained!
        try state.save(to: file)
        let diskBytes = try Data(contentsOf: file).count
        XCTAssertLessThanOrEqual(diskBytes, FeedbackFollowUpState.maxEncodedBytes)
        let reloaded = try FeedbackFollowUpState.load(from: file)
        XCTAssertEqual(reloaded.reports.count, 150)
        XCTAssertTrue(reloaded.reports.allSatisfy { $0.issue?.body.isEmpty == true })
    }

    // MARK: - S1-09, S1-10, S1-11: Material window race guards & sample preservation


    // MARK: - S1-14, S1-21, S1-23: History clear failure, idempotent enable, general feedback kind


    @MainActor
    func testRedundantEnableTrueWhileRefreshSuspendedDoesNotDeadlockFutureRefreshes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-enable-\(UUID().uuidString)", isDirectory: true)
        R2SuspendGitHubProtocol.reset()
        defer {
            R2SuspendGitHubProtocol.reset()
            try? FileManager.default.removeItem(at: dir)
        }

        let suite = "Round2FeedbackConsentTests.\(UUID().uuidString)"
        let isolatedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { isolatedDefaults.removePersistentDomain(forName: suite) }
        isolatedDefaults.set(true, forKey: "feedback.followReplies")

        let file = dir.appendingPathComponent("state.json")
        var state = FeedbackFollowUpState()
        state.register(incident: UUID(), date: Date())
        try state.save(to: file)

        let sem = DispatchSemaphore(value: 0)
        let hit = expectation(description: "first fetch started")
        R2SuspendGitHubProtocol.sem = sem
        R2SuspendGitHubProtocol.firstHit = hit

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [R2SuspendGitHubProtocol.self]
        let controller = FeedbackFollowUpController(
            file: file,
            session: URLSession(configuration: config),
            defaults: isolatedDefaults,
            attachmentJobsProvider: { [] }
        )
        controller.refresh(force: true)
        await fulfillment(of: [hit], timeout: 2)

        // Redundant enable(true) while first refresh is suspended MUST NOT orphan syncing = true!
        controller.enable(true)
        sem.signal()
        try await Task.sleep(nanoseconds: 150_000_000)

        // Next forced Check Now MUST execute a second request!
        let before = R2SuspendGitHubProtocol.requestCount
        controller.refresh(force: true)
        for _ in 0..<50 {
            if R2SuspendGitHubProtocol.requestCount > before { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThan(R2SuspendGitHubProtocol.requestCount, before, "Redundant enable(true) must not leave syncing stuck")
    }
}
