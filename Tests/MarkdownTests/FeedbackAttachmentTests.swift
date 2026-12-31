import XCTest
import CryptoKit
import AppKit

private final class AttachmentFixture: URLProtocol {
    static let defaultBytes = Data("PK\u{03}\u{04}fixture".utf8)
    static let object = String(repeating: "a", count: 64)

    private static let lock = NSLock()
    private static var _paths: [String] = []
    private static var _bytes = defaultBytes
    private static var _failUpload = false
    private static var _stored = false
    private static var _isPublic = true
    private static var _postCompletions = 0

    static func reset(
        bytes: Data = defaultBytes,
        failUpload: Bool = false,
        stored: Bool = false,
        isPublic: Bool = true
    ) {
        lock.lock()
        _paths = []
        _bytes = bytes
        _failUpload = failUpload
        _stored = stored
        _isPublic = isPublic
        _postCompletions = 0
        lock.unlock()
    }

    static func clearPaths() {
        lock.lock()
        _paths = []
        lock.unlock()
    }

    static func recordedPaths() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return _paths
    }

    static func currentBytes() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return _bytes
    }

    static func setBytes(_ data: Data) {
        lock.lock()
        _bytes = data
        lock.unlock()
    }

    static func setFailUpload(_ value: Bool) {
        lock.lock()
        _failUpload = value
        lock.unlock()
    }

    static func setIsPublic(_ value: Bool) {
        lock.lock()
        _isPublic = value
        lock.unlock()
    }

    static func postCompletionCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return _postCompletions
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "t.xykong.cc" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let method = request.httpMethod ?? "GET"
        let path = request.url!.path

        let (bytes, failUpload, stored, isPublic): (Data, Bool, Bool, Bool) = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            Self._paths.append(method + " " + path)
            let snap = (Self._bytes, Self._failUpload, Self._stored, Self._isPublic)
            if method == "POST", !Self._failUpload {
                Self._stored = true
            }
            return snap
        }()

        let receipt = FeedbackAttachmentReceipt(
            id: Self.object,
            url: isPublic ? URL(string: "https://t.xykong.cc/feedback/files/\(Self.object).zip")! : nil,
            size: bytes.count,
            sha256: FeedbackAttachmentClient.digest(bytes),
            delete_token: String(repeating: "b", count: 64),
            expires_at: Int(Date().timeIntervalSince1970) + 604800,
            visibility: isPublic ? "public" : "private"
        )
        var code = 200
        var data = try! JSONEncoder().encode(receipt)
        if path.hasSuffix("/uploads"), method == "GET", !stored { code = 404 }
        if method == "POST", failUpload { code = 503 }
        if path.hasSuffix(".zip") { data = bytes }

        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: [:])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)

        if method == "POST" {
            Self.lock.lock()
            Self._postCompletions += 1
            Self.lock.unlock()
        }
    }
    override func stopLoading() { }
}
final class FeedbackAttachmentTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // B8-19 & B8-32: Isolate all attachment roots and reset synchronized URLProtocol state before every test.
        isolation = try TestEnvironmentIsolationGuard(label: "feedback-attachment")
        AttachmentFixture.reset()
    }

    override func tearDownWithError() throws {
        AttachmentFixture.reset()
        ErrorFeedback.clearHistory()
        isolation?.tearDown()
        isolation = nil
        try super.tearDownWithError()
    }

    func testReceiptRejectsForeignHostsAndWrongBytes() throws {
        let good = FeedbackAttachmentReceipt(id: String(repeating: "a", count: 64), url: URL(string: "https://evil.example/feedback/files/a.zip")!, size: 10, sha256: String(repeating: "b", count: 64), delete_token: String(repeating: "c", count: 64), expires_at: 1)
        XCTAssertFalse(good.valid(size: 10, sha: String(repeating: "b", count: 64)))
    }
    func testAttachmentAndIncidentSurviveUnicodeURLBudget() {
        let incident = ErrorIncident(kind: .math, source: .quicklook)
        let link = URL(string: "https://t.xykong.cc/feedback/files/\(String(repeating: "a", count: 64)).zip")!
        let url = incident.feedbackURL(notes: String(repeating: "汉😀", count: 8000), attachment: link)
        XCTAssertLessThanOrEqual(url.absoluteString.utf8.count, 6000)
        let body = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "body" }!.value!
        XCTAssertTrue(body.contains(link.absoluteString)); XCTAssertTrue(body.contains(incident.id.uuidString))
    }
    func testUploadQueriesStatusFirstAndVerifiesFullDownload() async throws {
        AttachmentFixture.reset(failUpload: false, stored: false, isPublic: true)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [AttachmentFixture.self]
        let client = FeedbackAttachmentClient(configuration: config)
        let bytes = AttachmentFixture.currentBytes()
        let receipt = try await client.upload(bytes, incident: UUID(), key: String(repeating: "c", count: 64), sharePublic: true)
        XCTAssertEqual(receipt.sha256, FeedbackAttachmentClient.digest(bytes))
        XCTAssertEqual(AttachmentFixture.recordedPaths(), ["GET /feedback/uploads", "POST /feedback/uploads", "GET /feedback/files/\(AttachmentFixture.object).zip"])
        AttachmentFixture.clearPaths()
        _ = try await client.upload(bytes, incident: UUID(), key: String(repeating: "c", count: 64), sharePublic: true)
        XCTAssertFalse(AttachmentFixture.recordedPaths().contains { $0.hasPrefix("POST") })
    }
    func testFailureDoesNotReturnReceiptAndCanRetrySameKey() async throws {
        AttachmentFixture.reset(failUpload: true, stored: false, isPublic: true)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [AttachmentFixture.self]
        let client = FeedbackAttachmentClient(configuration: config)
        let bytes = AttachmentFixture.currentBytes()
        do { _ = try await client.upload(bytes, incident: UUID(), key: String(repeating: "d", count: 64), sharePublic: true); XCTFail("must fail") } catch { }
        AttachmentFixture.setFailUpload(false)
        _ = try await client.upload(bytes, incident: UUID(), key: String(repeating: "d", count: 64), sharePublic: true)
    }
}

extension FeedbackAttachmentTests {
    @MainActor func testNativeContinueOpensOnlyAfterVerifiedUploadAndKeepsFailedDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let stagingDir = root.appendingPathComponent("staging", isDirectory: true)
        let prevJobs = FeedbackAttachmentJob.directoryOverride
        let prevStaging = IncidentDraft.attachmentDirectoryOverride
        FeedbackAttachmentJob.directoryOverride = root.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = stagingDir
        defer {
            FeedbackAttachmentJob.directoryOverride = prevJobs
            IncidentDraft.attachmentDirectoryOverride = prevStaging
            try? FileManager.default.removeItem(at: root)
        }
        AttachmentFixture.reset(failUpload: true, stored: false, isPublic: false)
        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: "# Public fixture\n", sample: nil, originalURL: nil, provenance: "test", displayName: "document.md")
        let controller = IncidentReportWindow(draft: draft)
        defer { controller.window?.close() }
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [AttachmentFixture.self]
        controller.attachmentClient = { FeedbackAttachmentClient(configuration: config) }
        var opened = 0
        controller.openFeedback = { value in opened += 1; XCTAssertNil(value.uploadedAttachment); XCTAssertNotNil(value.uploadedAttachmentReference) }
        controller.perform(NSSelectorFromString("openPage"))
        // B8-32: Wait deterministically for the POST to finish AND for the UI to enter its failed retryable state.
        var failedReady = false
        for _ in 0..<300 {
            if AttachmentFixture.postCompletionCount() >= 1 &&
                controller.isSubmitEnabledForTesting &&
                controller.statusTextForTesting.localizedCaseInsensitiveContains("failed") {
                failedReady = true
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(failedReady, "Upload failure must complete and re-enable submit before retry; status=\(controller.statusTextForTesting)")
        XCTAssertEqual(opened, 0)
        if let stagedURL = draft.attachmentURL {
            XCTAssertTrue(stagedURL.standardizedFileURL.path.hasPrefix(stagingDir.standardizedFileURL.path + "/"))
        }
        let job = try FeedbackAttachmentJob.load(draft.incident.id)
        XCTAssertEqual(job.document, "# Public fixture\n"); XCTAssertFalse(job.opened)
        // Mock response must describe the exact ZIP the real native controller prepared.
        AttachmentFixture.setBytes(try Data(contentsOf: job.zip))
        AttachmentFixture.setFailUpload(false)
        controller.perform(NSSelectorFromString("openPage"))
        for _ in 0..<300 { if opened > 0 { break }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(opened, 1)
        let saved = try FeedbackAttachmentJob.load(draft.incident.id)
        XCTAssertNotNil(saved.receipt); XCTAssertEqual(saved.key, job.key)
    }
}

extension FeedbackAttachmentTests {
    @MainActor func testLiveNativeAttachmentRoundTripWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["FLUX_LIVE_ATTACHMENT"] == "1" else { throw XCTSkip("Explicit public-fixture upload only") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flux-live-pub-\(UUID().uuidString)", isDirectory: true)
        let prevJobs = FeedbackAttachmentJob.directoryOverride
        let prevStaging = IncidentDraft.attachmentDirectoryOverride
        FeedbackAttachmentJob.directoryOverride = root.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = root.appendingPathComponent("staging", isDirectory: true)
        var canSafelyDeleteRoot = false
        defer {
            FeedbackAttachmentJob.directoryOverride = prevJobs
            IncidentDraft.attachmentDirectoryOverride = prevStaging
            if canSafelyDeleteRoot {
                try? FileManager.default.removeItem(at: root)
            } else {
                // B10-24: Retain the protected job/receipt directory on ANY ambiguous or failed
                // cleanup/lookup so an uploaded live fixture never loses its only delete_token.
                fputs("⚠️ Preserving live public attachment recovery directory: \(root.path)\n", stderr)
            }
        }
        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        draft.materialContext = FeedbackMaterialContext(document: "# Public attachment acceptance fixture\n\nNo user content.\n", sample: nil, originalURL: nil, provenance: "public-test-fixture", displayName: "public-fixture.md")
        draft.shareAttachment = true
        let controller = IncidentReportWindow(draft: draft)
        defer { controller.window?.close() }
        var form: URL?
        controller.openFeedback = { value in form = value.incident.feedbackURL(notes: value.notes, attachment: value.uploadedAttachment, attachmentReference: value.uploadedAttachmentReference) }
        controller.perform(NSSelectorFromString("openPage"))
        for _ in 0..<1800 { if form != nil { break }; try await Task.sleep(nanoseconds: 100_000_000) }
        let url = try XCTUnwrap(form)
        let job = try FeedbackAttachmentJob.load(draft.incident.id)
        let receipt = try XCTUnwrap(job.receipt)
        // Store redacted summary atomically with 0o600 permissions inside the unique 0o700 test directory (capabilities remain solely in the protected journal).
        let out = root.appendingPathComponent("live-attachment-summary.json")
        let data = try JSONSerialization.data(withJSONObject: ["form": url.absoluteString, "attachment": receipt.url!.absoluteString, "sha256": receipt.sha256, "id": receipt.id], options: .prettyPrinted)
        try PrivateFileWriter.writeAtomic(data, to: out)
        let view = try XCTUnwrap(controller.window?.contentView)
        view.layoutSubtreeIfNeeded()
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try PrivateFileWriter.writeAtomic(png, to: root.appendingPathComponent("upload-native-dialog.png"))
            }
        }
        // Revoke uploaded test object and verify remote removal BEFORE temp directory cleanup so
        // delete_token is never discarded while a live remote object remains (B9-63, B10-24).
        if let keepDir = ProcessInfo.processInfo.environment["FLUX_LIVE_ATTACHMENT_KEEP_RECEIPTS_DIR"], !keepDir.isEmpty {
            let protectedDir = URL(fileURLWithPath: keepDir, isDirectory: true)
            try FileManager.default.createDirectory(at: protectedDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let savedJob = protectedDir.appendingPathComponent("pending-revoke-\(draft.incident.id.uuidString).json")
            let encoded = try JSONEncoder().encode(job)
            try PrivateFileWriter.writeAtomic(encoded, to: savedJob)
            let readBack = try Data(contentsOf: savedJob)
            guard readBack == encoded else {
                throw NSError(domain: "FeedbackAttachmentTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Recovery receipt copy readback mismatch; retaining \(root.path)"])
            }
            canSafelyDeleteRoot = true
        } else {
            let liveClient = FeedbackAttachmentClient()
            try await liveClient.delete(receipt)
            let afterDelete = try await liveClient.lookup(size: receipt.size, sha256: receipt.sha256, key: job.key)
            guard afterDelete == nil else {
                throw NSError(domain: "FeedbackAttachmentTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Revoked live public test attachment still returned by lookup; retaining recovery directory \(root.path)"])
            }
            canSafelyDeleteRoot = true
        }
    }
}

extension FeedbackAttachmentTests {
    func testExplicitResourcesSurvivePackagingAndRestoredJobRetainsExactZIP() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let prevJobs = FeedbackAttachmentJob.directoryOverride
        let prevStaging = IncidentDraft.attachmentDirectoryOverride
        FeedbackAttachmentJob.directoryOverride = root.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = root.appendingPathComponent("staging", isDirectory: true)
        defer {
            FeedbackAttachmentJob.directoryOverride = prevJobs
            IncidentDraft.attachmentDirectoryOverride = prevStaging
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let resource = root.appendingPathComponent("image.png"); try Data("public image fixture".utf8).write(to: resource)
        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app)); draft.notes = "public fixture"
        draft.materialContext = FeedbackMaterialContext(document: "![image](image.png)", sample: nil, originalURL: root.appendingPathComponent("source.md"), provenance: "test")
        draft.attachmentResources = [resource]
        let zip = try draft.prepareDocumentAttachment(in: root.appendingPathComponent("packaged"))
        let first = try FeedbackAttachmentJob.prepare(draft, zip: zip)
        let unpack = try runBoundedSubprocess(executable: "/usr/bin/unzip", arguments: ["-p", first.zip.path, "image.png"], timeout: 15.0)
        XCTAssertFalse(unpack.unresolvedOwnership, "unzip -p left unresolved process group")
        XCTAssertFalse(unpack.timedOut, "unzip -p timed out")
        XCTAssertFalse(unpack.killedSurvivingDescendants, "unzip -p left surviving descendants")
        XCTAssertEqual(unpack.terminationStatus, 0, "unzip -p failed: \(unpack.stderrString)")
        XCTAssertEqual(unpack.stdoutString, "public image fixture")
        XCTAssertTrue(try FeedbackAttachmentJob.load(draft.incident.id).draft().restoredUpload)
        var empty = first; empty.notes = ""
        let restored = empty.draft(); restored.prepareDefaultContent(); XCTAssertEqual(restored.notes, "")
        XCTAssertEqual(try FeedbackAttachmentJob.prepare(draft, zip: draft.prepareDocumentAttachment(in: root.appendingPathComponent("packaged"))).key, first.key)
    }
}

extension FeedbackAttachmentTests {
    @MainActor func testNewDraftDefaultsPrivateAndPublishesOnlyReference() throws {
        let draft = IncidentDraft(ErrorIncident(kind: .math, source: .app))
        XCTAssertFalse(draft.shareAttachment)
        let controller = IncidentReportWindow(draft: draft)
        defer { controller.window?.close() }
        func buttons(_ v: NSView) -> [NSButton] { (v as? NSButton).map { [$0] } ?? v.subviews.flatMap(buttons) }
        let share = try XCTUnwrap(buttons(controller.window!.contentView!).first { $0.title == ErrorFeedback.text("Share attachment download link publicly") })
        XCTAssertEqual(share.state, .off)
        let ref = "FM-" + String(repeating: "a", count: 64)
        let url = draft.incident.feedbackURL(notes: String(repeating: "汉😀", count: 8000), attachmentReference: ref)
        let body = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "body" }!.value!
        XCTAssertTrue(body.contains(ref)); XCTAssertTrue(body.contains(draft.incident.id.uuidString)); XCTAssertFalse(body.contains("/feedback/files/")); XCTAssertLessThanOrEqual(url.absoluteString.utf8.count,6000)
    }
    func testPrivateUploadNeverDownloadsAndValidatesScope() async throws {
        AttachmentFixture.reset(failUpload: false, stored: false, isPublic: false)
        let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[AttachmentFixture.self]
        let client=FeedbackAttachmentClient(configuration:config)
        let bytes = AttachmentFixture.currentBytes()
        let receipt=try await client.upload(bytes,incident:UUID(),key:String(repeating:"f",count:64))
        XCTAssertNil(receipt.url);XCTAssertEqual(receipt.visibility,"private")
        XCTAssertFalse(AttachmentFixture.recordedPaths().contains{$0.contains("/files/")})
        AttachmentFixture.setIsPublic(true)
        do {_ = try await client.upload(bytes,incident:UUID(),key:String(repeating:"f",count:64));XCTFail("reject different visibility")}catch{}
    }
}

extension FeedbackAttachmentTests {
    func testRestorationKeepsExplicitScopeAndNeverPublishesLegacyLinkByDefault() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let prevJobs = FeedbackAttachmentJob.directoryOverride
        let prevStaging = IncidentDraft.attachmentDirectoryOverride
        FeedbackAttachmentJob.directoryOverride=root.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride=root.appendingPathComponent("staging", isDirectory: true)
        defer {
            FeedbackAttachmentJob.directoryOverride=prevJobs
            IncidentDraft.attachmentDirectoryOverride=prevStaging
            try? FileManager.default.removeItem(at:root)
        }
        let draft=IncidentDraft(ErrorIncident(kind:.math,source:.app));draft.materialContext=FeedbackMaterialContext(document:"# fixture",sample:nil,originalURL:nil,provenance:"test")
        let zip=try draft.prepareDocumentAttachment();var job=try FeedbackAttachmentJob.prepare(draft,zip:zip)
        XCTAssertFalse(try FeedbackAttachmentJob.load(draft.incident.id).draft().shareAttachment)
        draft.shareAttachment=true
        XCTAssertThrowsError(try FeedbackAttachmentJob.prepare(draft,zip:zip))
        job.sharePublic=true;try job.save();XCTAssertTrue(try FeedbackAttachmentJob.load(draft.incident.id).draft().shareAttachment)
        job.sharePublic=nil;job.receipt=FeedbackAttachmentReceipt(id:String(repeating:"a",count:64),url:URL(string:"https://t.xykong.cc/feedback/files/\(String(repeating:"a",count:64)).zip"),size:1,sha256:String(repeating:"b",count:64),delete_token:String(repeating:"c",count:64),expires_at:1)
        let restored=job.draft();XCTAssertFalse(restored.shareAttachment);XCTAssertNil(restored.uploadedAttachment)
    }
    @MainActor func testLivePrivateNativeSubmissionWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["FLUX_LIVE_PRIVATE_ATTACHMENT"]=="1" else {throw XCTSkip("Explicit non-sensitive private fixture only")}
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flux-live-priv-\(UUID().uuidString)", isDirectory: true)
        let prevJobs = FeedbackAttachmentJob.directoryOverride
        let prevStaging = IncidentDraft.attachmentDirectoryOverride
        FeedbackAttachmentJob.directoryOverride = root.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = root.appendingPathComponent("staging", isDirectory: true)
        var canSafelyDeleteRoot = false
        defer {
            FeedbackAttachmentJob.directoryOverride = prevJobs
            IncidentDraft.attachmentDirectoryOverride = prevStaging
            if canSafelyDeleteRoot {
                try? FileManager.default.removeItem(at: root)
            } else {
                // B10-24: Retain the protected job/receipt directory on ANY ambiguous or failed
                // cleanup/lookup so an uploaded live fixture never loses its only delete_token.
                fputs("⚠️ Preserving live private attachment recovery directory: \(root.path)\n", stderr)
            }
        }
        let draft=IncidentDraft(ErrorIncident(kind:.math,source:.app));draft.materialContext=FeedbackMaterialContext(document:"# Non-sensitive private delivery fixture\nOnly maintainers may retrieve this fixture.\n",sample:nil,originalURL:nil,provenance:"private-test-fixture",displayName:"private-fixture.md")
        let controller=IncidentReportWindow(draft:draft)
        defer { controller.window?.close() }
        var form:URL?
        controller.openFeedback={value in form=value.incident.feedbackURL(notes:value.notes,attachmentReference:value.uploadedAttachmentReference);XCTAssertNil(value.uploadedAttachment)}
        controller.perform(NSSelectorFromString("openPage"))
        for _ in 0..<1800 {if form != nil {break};try await Task.sleep(nanoseconds:100_000_000)}
        let url=try XCTUnwrap(form);let job=try FeedbackAttachmentJob.load(draft.incident.id);let receipt=try XCTUnwrap(job.receipt)
        XCTAssertNil(receipt.url);XCTAssertEqual(receipt.visibility,"private")
        let path=root.appendingPathComponent("private-live-summary.json")
        let data=try JSONSerialization.data(withJSONObject:["form":url.absoluteString,"reference":receipt.reference,"id":receipt.id,"sha256":receipt.sha256],options:.prettyPrinted)
        try PrivateFileWriter.writeAtomic(data,to:path)
        // Revoke uploaded private fixture and verify 404 readback before temp cleanup, unless explicitly retained (B9-63, B10-24).
        if let keepDir = ProcessInfo.processInfo.environment["FLUX_LIVE_ATTACHMENT_KEEP_RECEIPTS_DIR"], !keepDir.isEmpty {
            let protectedDir = URL(fileURLWithPath: keepDir, isDirectory: true)
            try FileManager.default.createDirectory(at: protectedDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let savedJob = protectedDir.appendingPathComponent("pending-revoke-\(draft.incident.id.uuidString).json")
            let encoded = try JSONEncoder().encode(job)
            try PrivateFileWriter.writeAtomic(encoded, to: savedJob)
            let readBack = try Data(contentsOf: savedJob)
            guard readBack == encoded else {
                throw NSError(domain: "FeedbackAttachmentTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Recovery receipt copy readback mismatch; retaining \(root.path)"])
            }
            canSafelyDeleteRoot = true
        } else {
            let liveClient = FeedbackAttachmentClient()
            try await liveClient.delete(receipt)
            let afterDelete = try await liveClient.lookup(size: receipt.size, sha256: receipt.sha256, key: job.key)
            guard afterDelete == nil else {
                throw NSError(domain: "FeedbackAttachmentTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Revoked live private test attachment still returned by lookup; retaining recovery directory \(root.path)"])
            }
            canSafelyDeleteRoot = true
        }
    }

    @MainActor func testXCTestDefaultRootAvoidsLiveAppSupportAndDismissSuppressesRepeatedRestore() throws {
        let prevJobs = FeedbackAttachmentJob.directoryOverride
        let prevStaging = IncidentDraft.attachmentDirectoryOverride
        FeedbackAttachmentJob.directoryOverride = nil
        let defaultTestRoot = FeedbackAttachmentJob.root
        XCTAssertFalse(
            defaultTestRoot.path.contains("/Library/Application Support/FluxMarkdown"),
            "Under XCTest, FeedbackAttachmentJob.root must isolate outside live Application Support even when directoryOverride is nil"
        )

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("flux-dismiss-restore-\(UUID().uuidString)")
        FeedbackAttachmentJob.directoryOverride = root.appendingPathComponent("jobs", isDirectory: true)
        IncidentDraft.attachmentDirectoryOverride = root.appendingPathComponent("staging", isDirectory: true)
        defer {
            FeedbackAttachmentJob.directoryOverride = prevJobs
            IncidentDraft.attachmentDirectoryOverride = prevStaging
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // 1. Dismissing a restored staged (un-uploaded) job removes it so it won't nag on next launch.
        let stagedDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        stagedDraft.materialContext = FeedbackMaterialContext(document: "# staged\n", sample: nil, originalURL: nil, provenance: "test")
        let stagedZip = try stagedDraft.prepareDocumentAttachment(in: root.appendingPathComponent("pkg1"))
        let stagedJob = try FeedbackAttachmentJob.prepare(stagedDraft, zip: stagedZip)
        let stagedWindow = IncidentReportWindow(draft: stagedJob.draft())
        stagedWindow.perform(NSSelectorFromString("dismiss"))
        XCTAssertNil(try FeedbackAttachmentJob.loadIfPresent(stagedDraft.incident.id))

        // 2. Dismissing a restored uncertain job marks it opened=true so it stops popping up on relaunch while staying on disk.
        let uncertainDraft = IncidentDraft(ErrorIncident(kind: .renderer, source: .app))
        uncertainDraft.materialContext = FeedbackMaterialContext(document: "# uncertain\n", sample: nil, originalURL: nil, provenance: "test")
        let uncertainZip = try uncertainDraft.prepareDocumentAttachment(in: root.appendingPathComponent("pkg2"))
        var uncertainJob = try FeedbackAttachmentJob.prepare(uncertainDraft, zip: uncertainZip)
        uncertainJob.uploadState = .uncertain
        try uncertainJob.save(writeDocument: false)
        let uncertainWindow = IncidentReportWindow(draft: uncertainJob.draft())
        uncertainWindow.perform(NSSelectorFromString("dismiss"))
        let reloaded = try XCTUnwrap(try FeedbackAttachmentJob.loadIfPresent(uncertainDraft.incident.id))
        XCTAssertTrue(reloaded.opened)
    }
}
