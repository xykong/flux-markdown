import Darwin
import Foundation
import CryptoKit

struct FeedbackAttachmentReceipt: Codable {
    let id: String
    let url: URL?
    let size: Int
    let sha256: String
    let delete_token: String
    let expires_at: Int
    let visibility: String
    let schema_version: Int?
    var reference: String { "FM-" + id }
    enum CodingKeys: String, CodingKey { case id, url, size, sha256, delete_token, expires_at, visibility, schema_version }
    init(id: String, url: URL?, size: Int, sha256: String, delete_token: String, expires_at: Int, visibility: String = "public", schema_version: Int? = 2) {
        self.id = id; self.url = url; self.size = size; self.sha256 = sha256; self.delete_token = delete_token
        self.expires_at = expires_at; self.visibility = visibility; self.schema_version = schema_version
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        url = try c.decodeIfPresent(URL.self, forKey: .url)
        size = try c.decode(Int.self, forKey: .size)
        sha256 = try c.decode(String.self, forKey: .sha256)
        delete_token = try c.decode(String.self, forKey: .delete_token)
        expires_at = try c.decode(Int.self, forKey: .expires_at)
        visibility = try c.decodeIfPresent(String.self, forKey: .visibility) ?? (url == nil ? "private" : "public")
        schema_version = try c.decodeIfPresent(Int.self, forKey: .schema_version)
        guard size >= 0, size <= FeedbackAttachmentJob.maxArchiveBytes, expires_at >= 0 else {
            throw FeedbackAttachmentError.invalid
        }
    }
    func valid(size: Int, sha: String) -> Bool {
        guard size >= 0, size <= FeedbackAttachmentJob.maxArchiveBytes, expires_at >= 0,
              Self.hex(id), Self.hex(delete_token), Self.hex(sha256), self.size == size, sha256 == sha else { return false }
        if visibility == "private" { return url == nil }
        guard visibility == "public", let url else { return false }
        let name = url.lastPathComponent
        guard name.hasSuffix(".zip") else { return false }
        let token = String(name.dropLast(4))
        return Self.hex(token) && url.absoluteString == "https://t.xykong.cc/feedback/files/\(token).zip"
    }
    static func hex(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

enum FeedbackAttachmentError: Error, Equatable {
    case invalid, http(Int), tooLarge, busy, existingJobConflict, capacityReached, tampered, unreadableJournal, transientReadError, persistenceFailed, timedOut, existingReceiptMissing, existingReceiptMismatch
}

enum ExistingReceiptVerificationResult {
    case matched(FeedbackAttachmentReceipt)
    case notFound
    case mismatched(FeedbackAttachmentReceipt)
}

enum FeedbackAttachmentMetadataInspection {
    case absent
    case loaded(FeedbackAttachmentJob)
    case corruptJournal
    case transientIOError(Error)
}

struct FeedbackAttachmentMetadataScanResult {
    let jobs: [FeedbackAttachmentJob]
    let unreadableIncidentIDs: [UUID]
    let corruptIncidentIDs: [UUID]
    /// Non-nil when listing the attachment root directory itself failed (distinct from ENOENT/empty root, Q11-14/H11-18).
    let rootError: Error?

    init(
        jobs: [FeedbackAttachmentJob],
        unreadableIncidentIDs: [UUID],
        corruptIncidentIDs: [UUID],
        rootError: Error? = nil
    ) {
        self.jobs = jobs
        self.unreadableIncidentIDs = unreadableIncidentIDs
        self.corruptIncidentIDs = corruptIncidentIDs
        self.rootError = rootError
    }
}

enum FeedbackAttachmentRevokeOutcome: Equatable {
    case localDiscarded
    case serverRevoked
    case absentOnServerDiscarded
    case pendingConfirmation
    case notFound
    case recoveredValid
    case keyMismatch
}

/// Streaming delegate that rejects redirects, validates response origin, and aborts oversized
/// advertised or chunked responses BEFORE buffering unbounded bytes into memory.
private final class BoundedAttachmentSessionDelegate: NSObject, URLSessionDataDelegate {
    private final class TaskState {
        let expectedURL: URL
        let maxBytes: Int
        let completion: (Result<(Data, Int), Error>) -> Void
        var statusCode: Int?
        var data = Data()
        var failure: Error?
        var finished = false

        init(expectedURL: URL, maxBytes: Int, completion: @escaping (Result<(Data, Int), Error>) -> Void) {
            self.expectedURL = expectedURL
            self.maxBytes = maxBytes
            self.completion = completion
        }
    }

    private let lock = NSLock()
    private var states: [Int: TaskState] = [:]

    func register(
        task: URLSessionDataTask,
        expectedURL: URL,
        maxBytes: Int,
        completion: @escaping (Result<(Data, Int), Error>) -> Void
    ) {
        lock.lock()
        states[task.taskIdentifier] = TaskState(expectedURL: expectedURL, maxBytes: maxBytes, completion: completion)
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        guard let state = states[dataTask.taskIdentifier] else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse, http.url == state.expectedURL else {
            state.failure = FeedbackAttachmentError.invalid
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(state.maxBytes) {
            state.failure = FeedbackAttachmentError.tooLarge
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        state.statusCode = http.statusCode
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let state = states[dataTask.taskIdentifier], !state.finished else {
            lock.unlock()
            dataTask.cancel()
            return
        }
        if state.data.count + data.count > state.maxBytes {
            state.failure = FeedbackAttachmentError.tooLarge
            state.data.removeAll(keepingCapacity: false)
            lock.unlock()
            dataTask.cancel()
            return
        }
        state.data.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let state = states.removeValue(forKey: task.taskIdentifier), !state.finished else {
            lock.unlock()
            return
        }
        state.finished = true
        let presetFailure = state.failure
        let status = state.statusCode
        let payload = state.data
        let completion = state.completion
        lock.unlock()

        if let presetFailure {
            completion(.failure(presetFailure))
        } else if let error {
            completion(.failure(error))
        } else if let status {
            completion(.success((payload, status)))
        } else {
            completion(.failure(FeedbackAttachmentError.invalid))
        }
    }
}

private final class CancelableDataTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func bind(_ task: URLSessionDataTask) {
        lock.lock()
        let shouldCancel = cancelled
        self.task = task
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let active = task
        lock.unlock()
        active?.cancel()
    }
}

final class FeedbackAttachmentClient {
    static let maxJSONResponseBytes = 64 * 1024

    private let delegate = BoundedAttachmentSessionDelegate()
    private var session: URLSession!
    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 90; configuration.timeoutIntervalForResource = 180
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func request(_ path: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://t.xykong.cc/feedback/" + path)!)
        r.httpMethod = method; r.httpBody = body
        r.setValue("FluxMarkdown-Feedback", forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { r.setValue(value, forHTTPHeaderField: key) }
        return r
    }
    private func send(_ request: URLRequest, maxResponseBytes: Int = FeedbackAttachmentClient.maxJSONResponseBytes) async throws -> (Data, Int) {
        try Task.checkCancellation()
        guard let expectedURL = request.url else { throw FeedbackAttachmentError.invalid }
        let box = CancelableDataTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.register(task: task, expectedURL: expectedURL, maxBytes: maxResponseBytes) { result in
                    continuation.resume(with: result)
                }
                box.bind(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }
    /// Read-only verification of an already-saved upload receipt: performs `GET /uploads` with
    /// `X-Upload-Key` (plus public download verification when `sharePublic`) and NEVER falls
    /// through to `POST /uploads` on 404 (Q22-44), while strictly distinguishing HTTP 404
    /// (`.notFound`) from a positive 200 receipt carrying a different object ID (`.mismatched`) (Q29-02).
    func verifyExistingDetailed(
        _ bytes: Data,
        key: String,
        expectedReceiptID: String,
        sharePublic: Bool
    ) async throws -> ExistingReceiptVerificationResult {
        guard !bytes.isEmpty, bytes.count <= FeedbackAttachmentJob.maxArchiveBytes, FeedbackAttachmentReceipt.hex(key) else {
            throw FeedbackAttachmentError.tooLarge
        }
        let sha = Self.digest(bytes)
        let (statusData, status) = try await send(request("uploads", headers: ["X-Upload-Key": key]))
        if status == 404 { return .notFound }
        guard status == 200 else { throw FeedbackAttachmentError.http(status) }
        let receipt = try JSONDecoder().decode(FeedbackAttachmentReceipt.self, from: statusData)
        guard receipt.schema_version == 2,
              receipt.visibility == (sharePublic ? "public" : "private"),
              receipt.valid(size: bytes.count, sha: sha) else { throw FeedbackAttachmentError.invalid }
        guard receipt.id == expectedReceiptID else { return .mismatched(receipt) }
        guard sharePublic, let url = receipt.url else { return .matched(receipt) }
        try Task.checkCancellation()
        let (download, code) = try await send(request("files/\(url.lastPathComponent)"), maxResponseBytes: bytes.count)
        guard code == 200, download.count == bytes.count, Self.digest(download) == sha else {
            throw FeedbackAttachmentError.invalid
        }
        return .matched(receipt)
    }

    func verifyExisting(
        _ bytes: Data,
        key: String,
        expectedReceiptID: String,
        sharePublic: Bool
    ) async throws -> FeedbackAttachmentReceipt? {
        switch try await verifyExistingDetailed(bytes, key: key, expectedReceiptID: expectedReceiptID, sharePublic: sharePublic) {
        case .matched(let receipt): return receipt
        case .notFound, .mismatched: return nil
        }
    }

    func upload(
        _ bytes: Data,
        incident: UUID,
        key: String,
        sharePublic: Bool = false,
        beforePost: (() async throws -> Void)? = nil
    ) async throws -> FeedbackAttachmentReceipt {
        guard !bytes.isEmpty, bytes.count <= FeedbackAttachmentJob.maxArchiveBytes, FeedbackAttachmentReceipt.hex(key) else {
            throw FeedbackAttachmentError.tooLarge
        }
        let sha = Self.digest(bytes)
        // Every retry reconciles the original capability first, including after a timeout/restart.
        let (statusData, status) = try await send(request("uploads", headers: ["X-Upload-Key": key]))
        let data: Data
        if status == 200 { data = statusData }
        else if status == 404 {
            try Task.checkCancellation()
            if let beforePost {
                try await beforePost()
            }
            try Task.checkCancellation()
            let (posted, code) = try await send(
                request(
                    "uploads",
                    method: "POST",
                    headers: [
                        "Content-Type": "application/zip",
                        "X-Incident-ID": incident.uuidString,
                        "X-Upload-Key": key,
                        "X-Content-SHA256": sha,
                        "X-Attachment-Visibility": sharePublic ? "public" : "private",
                    ],
                    body: bytes
                )
            )
            guard code == 200 else { throw FeedbackAttachmentError.http(code) }
            data = posted
        } else { throw FeedbackAttachmentError.http(status) }
        let receipt = try JSONDecoder().decode(FeedbackAttachmentReceipt.self, from: data)
        guard receipt.schema_version == 2,
              receipt.visibility == (sharePublic ? "public" : "private"),
              receipt.valid(size: bytes.count, sha: sha) else { throw FeedbackAttachmentError.invalid }
        guard sharePublic, let url = receipt.url else { return receipt }
        try Task.checkCancellation()
        // Cap public download verification tightly to the exact expected archive size.
        let (download, code) = try await send(request("files/\(url.lastPathComponent)"), maxResponseBytes: bytes.count)
        guard code == 200, download.count == bytes.count, Self.digest(download) == sha else {
            throw FeedbackAttachmentError.invalid
        }
        return receipt
    }
    func lookup(_ bytes: Data, key: String) async throws -> FeedbackAttachmentReceipt? {
        try await lookup(size: bytes.count, sha256: Self.digest(bytes), key: key)
    }
    func lookup(size: Int, sha256: String, key: String) async throws -> FeedbackAttachmentReceipt? {
        let (data, code) = try await send(request("uploads", headers: ["X-Upload-Key": key]))
        if code == 404 { return nil }
        guard code == 200 else { throw FeedbackAttachmentError.http(code) }
        let receipt = try JSONDecoder().decode(FeedbackAttachmentReceipt.self, from: data)
        guard receipt.valid(size: size, sha: sha256) else { throw FeedbackAttachmentError.invalid }
        return receipt
    }
    func deleteDetailed(_ receipt: FeedbackAttachmentReceipt) async throws -> Int {
        guard receipt.valid(size: receipt.size, sha: receipt.sha256) else { throw FeedbackAttachmentError.invalid }
        let (_, code) = try await send(request("objects/\(receipt.id)", method: "DELETE", headers: ["X-Delete-Token": receipt.delete_token]))
        guard code == 204 || code == 404 else { throw FeedbackAttachmentError.http(code) }
        return code
    }
    func delete(_ receipt: FeedbackAttachmentReceipt) async throws {
        _ = try await deleteDetailed(receipt)
    }
    func associate(_ receipt: FeedbackAttachmentReceipt, issue: Int) async throws {
        guard receipt.valid(size: receipt.size, sha: receipt.sha256) else { throw FeedbackAttachmentError.invalid }
        let data = try JSONSerialization.data(withJSONObject: ["issue": issue])
        let (_, code) = try await send(request("objects/\(receipt.id)/issue", method: "POST", headers: ["X-Delete-Token": receipt.delete_token, "Content-Type": "application/json"], body: data))
        guard code == 204 else { throw FeedbackAttachmentError.http(code) }
    }
}

/// Process-local + cross-process advisory lock coordinating all journal directory reads/mutations
/// so concurrent writers or windows can never revive a deleted job or clobber a newer revision.
/// Supports bounded deadlines and cooperative cancellation across both process-local reentrant
/// acquisition and cross-process `flock` contention (Q16-07).
private enum FeedbackAttachmentJournalLock {
    private static let condition = NSCondition()
    private static var ownerThread: Thread?
    private static var lockDepth = 0

    private static func acquireProcessLock(deadline: Date?, shouldCancel: (() -> Bool)?) throws {
        let current = Thread.current
        condition.lock()
        defer { condition.unlock() }
        while true {
            if ownerThread == nil {
                ownerThread = current
                lockDepth = 1
                return
            }
            if ownerThread === current {
                lockDepth += 1
                return
            }
            if shouldCancel?() == true {
                throw CancellationError()
            }
            if let deadline {
                let now = Date()
                if now >= deadline {
                    throw FeedbackAttachmentError.timedOut
                }
                let waitUntil = min(deadline, now.addingTimeInterval(0.02))
                condition.wait(until: waitUntil)
            } else if shouldCancel != nil {
                condition.wait(until: Date().addingTimeInterval(0.02))
            } else {
                condition.wait()
            }
        }
    }

    private static func releaseProcessLock() {
        condition.lock()
        lockDepth = max(0, lockDepth - 1)
        if lockDepth == 0 {
            ownerThread = nil
            condition.broadcast()
        }
        condition.unlock()
    }

    static func withLock<T>(
        root: URL,
        createRoot: Bool = false,
        deadline: Date? = nil,
        shouldCancel: (() -> Bool)? = nil,
        _ body: () throws -> T
    ) throws -> T {
        try acquireProcessLock(deadline: deadline, shouldCancel: shouldCancel)
        defer { releaseProcessLock() }
        if shouldCancel?() == true { throw CancellationError() }
        if let deadline, Date() >= deadline { throw FeedbackAttachmentError.timedOut }
        if createRoot {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        }
        guard FileManager.default.fileExists(atPath: root.path) else {
            return try body()
        }
        let lockFile = root.appendingPathComponent(".journal.lock")
        let fd = lockFile.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw FeedbackAttachmentError.persistenceFailed
        }
        var locked = false
        defer {
            if locked { _ = flock(fd, LOCK_UN) }
            Darwin.close(fd)
        }
        if deadline != nil || shouldCancel != nil {
            while true {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    locked = true
                    break
                }
                let err = errno
                if err == EINTR { continue }
                if err != EWOULDBLOCK {
                    throw FeedbackAttachmentError.persistenceFailed
                }
                if shouldCancel?() == true {
                    throw CancellationError()
                }
                if let deadline, Date() >= deadline {
                    throw FeedbackAttachmentError.timedOut
                }
                usleep(15_000)
            }
        } else {
            while flock(fd, LOCK_EX) != 0 {
                if errno == EINTR { continue }
                throw FeedbackAttachmentError.persistenceFailed
            }
            locked = true
        }
        if shouldCancel?() == true { throw CancellationError() }
        if let deadline, Date() >= deadline { throw FeedbackAttachmentError.timedOut }
        return try body()
    }
}

/// Lightweight Codable projection that skips any legacy inline `"document"` string during
/// metadata-only listing/pruning so startup retains zero megabytes of legacy document bodies.
private struct FeedbackAttachmentMetadataProjection: Decodable {
    let incident: ErrorIncident
    let notes: String
    let includeDiagnostics: Bool
    let displayName: String
    let fingerprint: String
    let key: String
    let receipt: FeedbackAttachmentReceipt?
    let sharePublic: Bool?
    let opened: Bool
    let linked: Bool
    let created: Date
    let zipSHA256: String?
    let zipSize: Int?
    let uploadState: FeedbackAttachmentJob.UploadState?
    let revision: Int?
    let mode: String?
    let lastAttemptAt: Date?
    let uncertainDeletionRequestedAt: Date?
    let hasCustomDiagnosticsSidecar: Bool?
    let linkedIssueNumber: Int?
    let resourceCount: Int?
    let customDiagnosticsSHA256: String?
    let sourceFormat: FeedbackDocumentFormat?
    let windowScope: FeedbackPreviewWindowScope?
    let startLineOffset: Int?
    let startLineUnknown: Bool?
    let provenance: String?
    let stagedRetryAt: Date?
    let receiptIDConflictDetected: Bool?
    let associationPendingIssueNumber: Int?
    let associationPendingReceiptID: String?
    let associationPendingAttemptID: String?
    let notesAutoGenerated: Bool?

    enum CodingKeys: String, CodingKey {
        case incident, notes, includeDiagnostics, displayName, fingerprint, key
        case receipt, sharePublic, opened, linked, created, zipSHA256, zipSize
        case uploadState, revision, mode, lastAttemptAt, uncertainDeletionRequestedAt
        case hasCustomDiagnosticsSidecar, linkedIssueNumber, resourceCount, customDiagnosticsSHA256
        case sourceFormat, windowScope, startLineOffset, startLineUnknown, provenance
        case stagedRetryAt, receiptIDConflictDetected
        case associationPendingIssueNumber, associationPendingReceiptID, associationPendingAttemptID, notesAutoGenerated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        incident = try c.decode(ErrorIncident.self, forKey: .incident)
        notes = try c.decode(String.self, forKey: .notes)
        includeDiagnostics = try c.decode(Bool.self, forKey: .includeDiagnostics)
        displayName = try c.decode(String.self, forKey: .displayName)
        fingerprint = try c.decode(String.self, forKey: .fingerprint)
        key = try c.decode(String.self, forKey: .key)
        receipt = try c.decodeIfPresent(FeedbackAttachmentReceipt.self, forKey: .receipt)
        sharePublic = try c.decodeIfPresent(Bool.self, forKey: .sharePublic)
        opened = try c.decodeIfPresent(Bool.self, forKey: .opened) ?? false
        linked = try c.decodeIfPresent(Bool.self, forKey: .linked) ?? false
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        zipSHA256 = try c.decodeIfPresent(String.self, forKey: .zipSHA256)
        zipSize = try c.decodeIfPresent(Int.self, forKey: .zipSize)
        uploadState = try c.decodeIfPresent(FeedbackAttachmentJob.UploadState.self, forKey: .uploadState)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision)
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        lastAttemptAt = try c.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        uncertainDeletionRequestedAt = try c.decodeIfPresent(Date.self, forKey: .uncertainDeletionRequestedAt)
        hasCustomDiagnosticsSidecar = try c.decodeIfPresent(Bool.self, forKey: .hasCustomDiagnosticsSidecar)
        linkedIssueNumber = try c.decodeIfPresent(Int.self, forKey: .linkedIssueNumber)
        resourceCount = try c.decodeIfPresent(Int.self, forKey: .resourceCount)
        customDiagnosticsSHA256 = try c.decodeIfPresent(String.self, forKey: .customDiagnosticsSHA256)
        sourceFormat = try c.decodeIfPresent(FeedbackDocumentFormat.self, forKey: .sourceFormat)
        windowScope = try c.decodeIfPresent(FeedbackPreviewWindowScope.self, forKey: .windowScope)
        startLineOffset = try c.decodeIfPresent(Int.self, forKey: .startLineOffset)
        startLineUnknown = try c.decodeIfPresent(Bool.self, forKey: .startLineUnknown)
        provenance = try c.decodeIfPresent(String.self, forKey: .provenance)
        stagedRetryAt = try c.decodeIfPresent(Date.self, forKey: .stagedRetryAt)
        receiptIDConflictDetected = try c.decodeIfPresent(Bool.self, forKey: .receiptIDConflictDetected)
        associationPendingIssueNumber = try c.decodeIfPresent(Int.self, forKey: .associationPendingIssueNumber)
        associationPendingReceiptID = try c.decodeIfPresent(String.self, forKey: .associationPendingReceiptID)
        associationPendingAttemptID = try c.decodeIfPresent(String.self, forKey: .associationPendingAttemptID)
        notesAutoGenerated = try c.decodeIfPresent(Bool.self, forKey: .notesAutoGenerated)
    }

    func toJob() throws -> FeedbackAttachmentJob {
        let job = FeedbackAttachmentJob(
            incident: incident,
            notes: notes,
            includeDiagnostics: includeDiagnostics,
            document: "",
            displayName: displayName,
            fingerprint: fingerprint,
            key: key,
            receipt: receipt,
            sharePublic: sharePublic,
            opened: opened,
            linked: linked,
            created: created,
            zipSHA256: zipSHA256,
            zipSize: zipSize,
            uploadState: uploadState,
            revision: revision,
            mode: mode,
            lastAttemptAt: lastAttemptAt,
            uncertainDeletionRequestedAt: uncertainDeletionRequestedAt,
            hasCustomDiagnosticsSidecar: hasCustomDiagnosticsSidecar,
            linkedIssueNumber: linkedIssueNumber,
            resourceCount: resourceCount,
            customDiagnosticsSHA256: customDiagnosticsSHA256,
            sourceFormat: sourceFormat,
            windowScope: windowScope,
            startLineOffset: startLineOffset,
            startLineUnknown: startLineUnknown,
            provenance: provenance,
            stagedRetryAt: stagedRetryAt,
            receiptIDConflictDetected: receiptIDConflictDetected,
            associationPendingIssueNumber: associationPendingIssueNumber,
            associationPendingReceiptID: associationPendingReceiptID,
            associationPendingAttemptID: associationPendingAttemptID,
            notesAutoGenerated: notesAutoGenerated
        )
        try job.validateMetadata()
        return job
    }
}

private struct LegacyEmbeddedDocumentOnly: Decodable {
    let document: String?
}

/// Private crash-recovery journal: capability never appears in a public URL/log.
/// Bulk document text lives in `document.txt` so `job.json` stays tiny and reliably readable.
struct FeedbackAttachmentJob: Codable, Identifiable {
    enum UploadState: String, Codable {
        case staged, uploading, uncertain, uploaded, revoked
    }

    var id: UUID { incident.id }
    var incident: ErrorIncident
    var notes: String
    var includeDiagnostics: Bool
    var document: String
    var displayName: String
    var fingerprint: String
    var key: String
    var receipt: FeedbackAttachmentReceipt?
    var sharePublic: Bool? = nil
    var opened = false
    var linked = false
    var created = Date()
    var zipSHA256: String? = nil
    var zipSize: Int? = nil
    var uploadState: UploadState? = nil
    var revision: Int? = nil
    var mode: String? = nil
    var lastAttemptAt: Date? = nil
    var uncertainDeletionRequestedAt: Date? = nil
    var hasCustomDiagnosticsSidecar: Bool? = nil
    /// Tracks the specific GitHub Issue number acknowledged by `associate` so switching
    /// a tracked incident to another Issue triggers reassociation (H7-14, Q7-25).
    var linkedIssueNumber: Int? = nil
    var resourceCount: Int? = nil
    var customDiagnosticsSHA256: String? = nil
    /// Preserves source format, provenance & preview excerpt scope across app restart restoration (Q17-10, Q24-08).
    var sourceFormat: FeedbackDocumentFormat? = nil
    var windowScope: FeedbackPreviewWindowScope? = nil
    var startLineOffset: Int? = nil
    var startLineUnknown: Bool? = nil
    var provenance: String? = nil
    /// Refreshed local retry timestamp recorded when the server confirms 404 expiry so an explicit
    /// replacement upload isn't immediately pruned by the 7-day staged-job sweep (Q30-01).
    var stagedRetryAt: Date? = nil
    /// Durable flag recording a confirmed HTTP 200 receipt ID conflict (`existingReceiptMismatch`)
    /// so subsequent retries stay blocked until explicit deletion reconciles the server copy (Q30-14).
    var receiptIDConflictDetected: Bool? = nil
    /// Durable pending-association intent recorded BEFORE posting `/associate` so an interrupted
    /// response or local CAS failure never allows expiry pruning to discard the sole deletion
    /// credential of a server-associated attachment (F-02).
    var associationPendingIssueNumber: Int? = nil
    var associationPendingReceiptID: String? = nil
    /// Unique token binding each association HTTP attempt to its post-POST completion CAS so a
    /// late response from another instance or older switch can never overwrite a newer target (R40 F-07).
    var associationPendingAttemptID: String? = nil
    /// Preserves whether `notes` was untouched auto-generated default summary text so toggling
    /// diagnostics off after staging/restart removes the automatically inserted app version (F-07).
    var notesAutoGenerated: Bool? = nil
    /// Transient in-memory carrier used only when rewriting nonterminal metadata of a legacy job
    /// that has no verified `document.txt` sidecar yet, so the inline `"document"` field is never lost (S2-03).
    private var preservedInlineLegacyDocument: String? = nil

    /// Receipt-less legacy jobs (missing `uploadState`) MUST default to `.uncertain` so
    /// Delete reconciles with the server and pruning never discards a live server key.
    /// Any active `uncertainDeletionRequestedAt` keeps non-revoked jobs in `.uncertain` so
    /// Continue stays blocked until deletion is reconciled (Q9-04).
    var effectiveUploadState: UploadState {
        if uploadState == .revoked { return .revoked }
        if uncertainDeletionRequestedAt != nil { return .uncertain }
        if let uploadState {
            // QS-03: Never treat a receipt-less `.uploaded` record as confirmed; fall back to
            // `.uncertain` so Delete can reconcile by key and enter the pending-deletion window.
            if uploadState == .uploaded && receipt == nil {
                return .uncertain
            }
            return uploadState
        }
        return receipt != nil ? .uploaded : .uncertain
    }
    /// User-facing upload state: treats persisted `.uploading` jobs with no live upload task
    /// in the current process (e.g. after crash/restart) as `.uncertain` instead of falsely
    /// claiming an upload is still in progress (S5-29).
    var displayUploadState: UploadState {
        let state = effectiveUploadState
        if state == .uploading && !FeedbackAttachmentCoordinator.isUploadActivelyRunning(incident: incident.id, key: key) {
            return .uncertain
        }
        return state
    }
    var effectiveRevision: Int { revision ?? 1 }
    var effectiveMode: String { mode ?? "document" }

    var statusLabelKey: String {
        switch displayUploadState {
        case .staged:
            return "Staged locally (not uploaded)"
        case .uploading:
            return "Uploading attachment…"
        case .uncertain:
            if uncertainDeletionRequestedAt != nil {
                return "Deletion pending confirmation"
            }
            return "Upload unconfirmed"
        case .uploaded:
            if receipt?.visibility == "public" || (sharePublic == true && receipt?.url != nil) {
                return "Uploaded (public link)"
            }
            return "Uploaded (private)"
        case .revoked:
            return "Uploaded attachment deleted."
        }
    }

    static let jobsDidChange = Notification.Name("FluxMarkdown.FeedbackAttachmentJobsChanged")
    static let maxMetadataBytes = 256 * 1024
    static let maxArchiveBytes = 25 * 1024 * 1024
    /// Grace period longer than `timeoutIntervalForResource` (180s) before a 404 lookup miss
    /// on an `.uncertain` POST can be treated as a terminal non-commit.
    static let uncertainCommitGraceSeconds: TimeInterval = 300
    static let maxValidRevision = Int.max - 1
    static var directoryOverride: URL?
    static var root: URL { directoryOverride ?? SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("FeedbackUploads", isDirectory: true) }
    var folder: URL { Self.root.appendingPathComponent(incident.id.uuidString, isDirectory: true) }
    var zip: URL { folder.appendingPathComponent("reproduction.zip") }
    var documentFile: URL { folder.appendingPathComponent("document.txt") }
    var diagnosticsFile: URL { folder.appendingPathComponent("diagnostics.txt") }
    var metadataFile: URL { folder.appendingPathComponent("job.json") }

    enum CodingKeys: String, CodingKey {
        case incident, notes, includeDiagnostics, document, displayName, fingerprint, key
        case receipt, sharePublic, opened, linked, created, zipSHA256, zipSize
        case uploadState, revision, mode, lastAttemptAt, uncertainDeletionRequestedAt
        case hasCustomDiagnosticsSidecar, linkedIssueNumber, resourceCount, customDiagnosticsSHA256
        case sourceFormat, windowScope, startLineOffset, startLineUnknown, provenance
        case stagedRetryAt, receiptIDConflictDetected
        case associationPendingIssueNumber, associationPendingReceiptID, associationPendingAttemptID, notesAutoGenerated
    }

    init(
        incident: ErrorIncident,
        notes: String,
        includeDiagnostics: Bool,
        document: String,
        displayName: String,
        fingerprint: String,
        key: String,
        receipt: FeedbackAttachmentReceipt? = nil,
        sharePublic: Bool? = nil,
        opened: Bool = false,
        linked: Bool = false,
        created: Date = Date(),
        zipSHA256: String? = nil,
        zipSize: Int? = nil,
        uploadState: UploadState? = nil,
        revision: Int? = nil,
        mode: String? = nil,
        lastAttemptAt: Date? = nil,
        uncertainDeletionRequestedAt: Date? = nil,
        hasCustomDiagnosticsSidecar: Bool? = nil,
        linkedIssueNumber: Int? = nil,
        resourceCount: Int? = nil,
        customDiagnosticsSHA256: String? = nil,
        sourceFormat: FeedbackDocumentFormat? = nil,
        windowScope: FeedbackPreviewWindowScope? = nil,
        startLineOffset: Int? = nil,
        startLineUnknown: Bool? = nil,
        provenance: String? = nil,
        stagedRetryAt: Date? = nil,
        receiptIDConflictDetected: Bool? = nil,
        associationPendingIssueNumber: Int? = nil,
        associationPendingReceiptID: String? = nil,
        associationPendingAttemptID: String? = nil,
        notesAutoGenerated: Bool? = nil
    ) {
        self.incident = incident
        self.notes = notes
        self.includeDiagnostics = includeDiagnostics
        self.document = document
        self.displayName = displayName
        self.fingerprint = fingerprint
        self.key = key
        self.receipt = receipt
        self.sharePublic = sharePublic
        self.opened = opened
        self.linked = linked
        self.created = created
        self.zipSHA256 = zipSHA256
        self.zipSize = zipSize
        self.uploadState = uploadState
        self.revision = revision
        self.mode = mode
        self.lastAttemptAt = lastAttemptAt
        self.uncertainDeletionRequestedAt = uncertainDeletionRequestedAt
        self.hasCustomDiagnosticsSidecar = hasCustomDiagnosticsSidecar
        self.linkedIssueNumber = linkedIssueNumber
        self.resourceCount = resourceCount
        self.customDiagnosticsSHA256 = customDiagnosticsSHA256
        self.sourceFormat = sourceFormat
        self.windowScope = windowScope
        self.startLineOffset = startLineOffset
        self.startLineUnknown = startLineUnknown
        self.provenance = provenance
        self.stagedRetryAt = stagedRetryAt
        self.receiptIDConflictDetected = receiptIDConflictDetected
        self.associationPendingIssueNumber = associationPendingIssueNumber
        self.associationPendingReceiptID = associationPendingReceiptID
        self.associationPendingAttemptID = associationPendingAttemptID
        self.notesAutoGenerated = notesAutoGenerated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        incident = try c.decode(ErrorIncident.self, forKey: .incident)
        notes = try c.decode(String.self, forKey: .notes)
        includeDiagnostics = try c.decode(Bool.self, forKey: .includeDiagnostics)
        document = try c.decodeIfPresent(String.self, forKey: .document) ?? ""
        displayName = try c.decode(String.self, forKey: .displayName)
        fingerprint = try c.decode(String.self, forKey: .fingerprint)
        key = try c.decode(String.self, forKey: .key)
        receipt = try c.decodeIfPresent(FeedbackAttachmentReceipt.self, forKey: .receipt)
        sharePublic = try c.decodeIfPresent(Bool.self, forKey: .sharePublic)
        opened = try c.decodeIfPresent(Bool.self, forKey: .opened) ?? false
        linked = try c.decodeIfPresent(Bool.self, forKey: .linked) ?? false
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        zipSHA256 = try c.decodeIfPresent(String.self, forKey: .zipSHA256)
        zipSize = try c.decodeIfPresent(Int.self, forKey: .zipSize)
        uploadState = try c.decodeIfPresent(UploadState.self, forKey: .uploadState)
        revision = try c.decodeIfPresent(Int.self, forKey: .revision)
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        lastAttemptAt = try c.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        uncertainDeletionRequestedAt = try c.decodeIfPresent(Date.self, forKey: .uncertainDeletionRequestedAt)
        hasCustomDiagnosticsSidecar = try c.decodeIfPresent(Bool.self, forKey: .hasCustomDiagnosticsSidecar)
        linkedIssueNumber = try c.decodeIfPresent(Int.self, forKey: .linkedIssueNumber)
        resourceCount = try c.decodeIfPresent(Int.self, forKey: .resourceCount)
        customDiagnosticsSHA256 = try c.decodeIfPresent(String.self, forKey: .customDiagnosticsSHA256)
        sourceFormat = try c.decodeIfPresent(FeedbackDocumentFormat.self, forKey: .sourceFormat)
        windowScope = try c.decodeIfPresent(FeedbackPreviewWindowScope.self, forKey: .windowScope)
        startLineOffset = try c.decodeIfPresent(Int.self, forKey: .startLineOffset)
        startLineUnknown = try c.decodeIfPresent(Bool.self, forKey: .startLineUnknown)
        provenance = try c.decodeIfPresent(String.self, forKey: .provenance)
        stagedRetryAt = try c.decodeIfPresent(Date.self, forKey: .stagedRetryAt)
        receiptIDConflictDetected = try c.decodeIfPresent(Bool.self, forKey: .receiptIDConflictDetected)
        associationPendingIssueNumber = try c.decodeIfPresent(Int.self, forKey: .associationPendingIssueNumber)
        associationPendingReceiptID = try c.decodeIfPresent(String.self, forKey: .associationPendingReceiptID)
        associationPendingAttemptID = try c.decodeIfPresent(String.self, forKey: .associationPendingAttemptID)
        notesAutoGenerated = try c.decodeIfPresent(Bool.self, forKey: .notesAutoGenerated)
        try validateMetadata()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(incident, forKey: .incident)
        try c.encode(notes, forKey: .notes)
        try c.encode(includeDiagnostics, forKey: .includeDiagnostics)
        // Store bulk document in document.txt so job.json stays small; preserve legacy inline document
        // on nonterminal rewrites until a verified document.txt sidecar exists (S2-03).
        if let preservedInlineLegacyDocument {
            try c.encode(preservedInlineLegacyDocument, forKey: .document)
        }
        try c.encode(displayName, forKey: .displayName)
        try c.encode(fingerprint, forKey: .fingerprint)
        try c.encode(key, forKey: .key)
        try c.encodeIfPresent(receipt, forKey: .receipt)
        try c.encodeIfPresent(sharePublic, forKey: .sharePublic)
        try c.encode(opened, forKey: .opened)
        try c.encode(linked, forKey: .linked)
        try c.encode(created, forKey: .created)
        try c.encodeIfPresent(zipSHA256, forKey: .zipSHA256)
        try c.encodeIfPresent(zipSize, forKey: .zipSize)
        try c.encodeIfPresent(uploadState, forKey: .uploadState)
        try c.encodeIfPresent(revision, forKey: .revision)
        try c.encodeIfPresent(mode, forKey: .mode)
        try c.encodeIfPresent(lastAttemptAt, forKey: .lastAttemptAt)
        try c.encodeIfPresent(uncertainDeletionRequestedAt, forKey: .uncertainDeletionRequestedAt)
        try c.encodeIfPresent(hasCustomDiagnosticsSidecar, forKey: .hasCustomDiagnosticsSidecar)
        try c.encodeIfPresent(linkedIssueNumber, forKey: .linkedIssueNumber)
        try c.encodeIfPresent(resourceCount, forKey: .resourceCount)
        try c.encodeIfPresent(customDiagnosticsSHA256, forKey: .customDiagnosticsSHA256)
        try c.encodeIfPresent(sourceFormat, forKey: .sourceFormat)
        try c.encodeIfPresent(windowScope, forKey: .windowScope)
        try c.encodeIfPresent(startLineOffset, forKey: .startLineOffset)
        try c.encodeIfPresent(startLineUnknown, forKey: .startLineUnknown)
        try c.encodeIfPresent(provenance, forKey: .provenance)
        try c.encodeIfPresent(stagedRetryAt, forKey: .stagedRetryAt)
        try c.encodeIfPresent(receiptIDConflictDetected, forKey: .receiptIDConflictDetected)
        try c.encodeIfPresent(associationPendingIssueNumber, forKey: .associationPendingIssueNumber)
        try c.encodeIfPresent(associationPendingReceiptID, forKey: .associationPendingReceiptID)
        try c.encodeIfPresent(associationPendingAttemptID, forKey: .associationPendingAttemptID)
        try c.encodeIfPresent(notesAutoGenerated, forKey: .notesAutoGenerated)
    }

    /// Verifies that `job.json` will STILL fit within `maxBytes` after adding the largest valid
    /// post-upload `FeedbackAttachmentReceipt` plus subsequent lifecycle fields (`lastAttemptAt`,
    /// `uncertainDeletionRequestedAt`, `linkedIssueNumber`, `uploadState = .uncertain`, and
    /// monotonically increasing `revision`) with safety headroom so a successful upload can never
    /// fail to durably record its receipt (Q27-08).
    func validatePostUploadMetadataBudget(maxBytes: Int = FeedbackAttachmentJob.maxMetadataBytes) throws {
        var probe = self
        if probe.receipt == nil {
            let maxHex = String(repeating: "f", count: 64)
            let maxPublicURL = URL(string: "https://t.xykong.cc/feedback/files/\(maxHex).zip")
            probe.receipt = FeedbackAttachmentReceipt(
                id: maxHex,
                url: maxPublicURL,
                size: FeedbackAttachmentJob.maxArchiveBytes,
                sha256: maxHex,
                delete_token: maxHex,
                expires_at: Int.max,
                visibility: "public",
                schema_version: 2
            )
        }
        probe.uploadState = .uncertain
        probe.lastAttemptAt = Date(timeIntervalSince1970: 253402300799)
        probe.uncertainDeletionRequestedAt = Date(timeIntervalSince1970: 253402300799)
        probe.stagedRetryAt = Date(timeIntervalSince1970: 253402300799)
        probe.receiptIDConflictDetected = true
        probe.associationPendingIssueNumber = Int.max
        probe.associationPendingReceiptID = String(repeating: "f", count: 64)
        probe.associationPendingAttemptID = UUID().uuidString
        probe.notesAutoGenerated = true
        probe.linkedIssueNumber = Int.max
        probe.linked = true
        probe.opened = true
        probe.revision = Int.max
        let encoded = try JSONEncoder().encode(probe)
        guard encoded.count + 1024 <= maxBytes else {
            throw FeedbackAttachmentError.tooLarge
        }
    }

    func validateMetadata() throws {
        guard incident.isValid, FeedbackAttachmentReceipt.hex(key) else {
            throw FeedbackAttachmentError.invalid
        }
        let validDates = (-62135596800.0...253402300799.0)
        guard created.timeIntervalSince1970.isFinite, validDates.contains(created.timeIntervalSince1970) else {
            throw FeedbackAttachmentError.invalid
        }
        if let lastAttemptAt, (!lastAttemptAt.timeIntervalSince1970.isFinite || !validDates.contains(lastAttemptAt.timeIntervalSince1970)) {
            throw FeedbackAttachmentError.invalid
        }
        if let uncertainDeletionRequestedAt, (!uncertainDeletionRequestedAt.timeIntervalSince1970.isFinite || !validDates.contains(uncertainDeletionRequestedAt.timeIntervalSince1970)) {
            throw FeedbackAttachmentError.invalid
        }
        if let stagedRetryAt, (!stagedRetryAt.timeIntervalSince1970.isFinite || !validDates.contains(stagedRetryAt.timeIntervalSince1970)) {
            throw FeedbackAttachmentError.invalid
        }
        if let revision {
            guard revision >= 1, revision <= Self.maxValidRevision else {
                throw FeedbackAttachmentError.invalid
            }
        }
        if let zipSize {
            guard zipSize >= 0, zipSize <= Self.maxArchiveBytes else {
                throw FeedbackAttachmentError.invalid
            }
        }
        if let zipSHA256 {
            guard FeedbackAttachmentReceipt.hex(zipSHA256) else {
                throw FeedbackAttachmentError.invalid
            }
        }
        if let mode {
            guard mode == "document" || mode == "sample" else {
                throw FeedbackAttachmentError.invalid
            }
        }
        if let startLineOffset {
            guard startLineOffset >= 0, startLineOffset <= 100_000_000 else {
                throw FeedbackAttachmentError.invalid
            }
        }
        if let provenance {
            guard !provenance.isEmpty, provenance.utf8.count <= 64 else {
                throw FeedbackAttachmentError.invalid
            }
        }
    }

    func checkedNextRevision() throws -> Int {
        let current = effectiveRevision
        guard current >= 1, current < Self.maxValidRevision else {
            throw FeedbackAttachmentError.invalid
        }
        return current + 1
    }

    private static func decodeMetadata(from url: URL, expectedID: UUID) throws -> Self {
        return try autoreleasepool {
            let data: Data
            do {
                // Legacy jobs embedded document inline up to 32 MiB; new jobs keep job.json tiny (< 256 KiB).
                data = try BoundedFileReader.read(url, maxBytes: 32 * 1024 * 1024, rejectSymlink: true)
            } catch let error as CocoaError where error.code == .fileReadTooLarge {
                throw FeedbackAttachmentError.tooLarge
            }
            let projected = try JSONDecoder().decode(FeedbackAttachmentMetadataProjection.self, from: data)
            let job = try projected.toJob()
            guard job.incident.id == expectedID else {
                throw FeedbackAttachmentError.invalid
            }
            return job
        }
    }

    /// Optional test hook invoked right before reading legacy inline `"document"` from `job.json` (R40 F-03).
    static var beforeLegacyEmbeddedDocumentReadForTesting: ((URL) throws -> Void)?
    /// Optional test hook invoked right before writing each staged repair component (`"document"`,
    /// `"diagnostics"`, `"zip"`, `"metadata"`, `"swap"`) (R40 F-04).
    static var beforeRepairComponentWriteForTesting: ((String) throws -> Void)?
    /// Optional test hook invoked inside `prepare` right before verifying an existing intact ZIP (R40 F-14).
    static var beforeExistingJobZipVerifyForTesting: (() -> Void)?

    /// Returns true ONLY when `document.txt` is a regular, non-symlink file that reads within bounds
    /// and decodes cleanly as valid UTF-8 (R40 F-03). Never mistakes invalid UTF-8 or a directory
    /// at the sidecar path for a readable sidecar.
    private static func hasReadableDocumentSidecar(in folder: URL) -> Bool {
        let docURL = folder.appendingPathComponent("document.txt")
        var st = stat()
        let isRegular = docURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
        }
        guard isRegular else { return false }
        guard let data = try? BoundedFileReader.read(docURL, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true),
              String(data: data, encoding: .utf8) != nil else {
            return false
        }
        return true
    }

    /// Reads any legacy embedded `"document"` field directly from `job.json` (throwing on read errors
    /// so nonterminal metadata rewrites NEVER silently discard an unreadable legacy draft — R40 F-03).
    private static func readLegacyEmbeddedDocument(in folder: URL) throws -> String? {
        let metaURL = folder.appendingPathComponent("job.json")
        try beforeLegacyEmbeddedDocumentReadForTesting?(metaURL)
        return try autoreleasepool {
            let data = try BoundedFileReader.read(metaURL, maxBytes: 32 * 1024 * 1024, rejectSymlink: true)
            return try JSONDecoder().decode(LegacyEmbeddedDocumentOnly.self, from: data).document
        }
    }

    /// Migrates a legacy embedded `"document"` field from `job.json` into a verified UTF-8
    /// `document.txt` sidecar atomically BEFORE any metadata-only rewrite drops the inline field.
    private static func migrateLegacyEmbeddedDocumentIfNeeded(folder: URL) throws {
        if hasReadableDocumentSidecar(in: folder) { return }
        let docURL = folder.appendingPathComponent("document.txt")
        if let legacyDoc = try readLegacyEmbeddedDocument(in: folder) {
            // Refuse to clobber a non-regular entry (e.g. a directory or symlink) at `document.txt`.
            var st = stat()
            let existing = docURL.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return lstat(path, &st)
            }
            if existing == 0 && (st.st_mode & S_IFMT) != S_IFREG {
                throw FeedbackAttachmentError.persistenceFailed
            }
            let bytes = Data(legacyDoc.utf8)
            guard bytes.count <= FeedbackReproduction.inputLimit else {
                throw FeedbackAttachmentError.tooLarge
            }
            try PrivateFileWriter.writeAtomic(bytes, to: docURL)
            // Verify the sidecar round-trips cleanly as exact UTF-8 before allowing job.json to omit `document`.
            let verify = try BoundedFileReader.read(docURL, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true)
            guard verify == bytes, String(data: verify, encoding: .utf8) == legacyDoc else {
                throw FeedbackAttachmentError.persistenceFailed
            }
        }
    }

    /// Loads small capability metadata only without reading `document.txt` or retaining legacy inline text.
    static func loadMetadata(_ id: UUID) throws -> Self {
        let url = root.appendingPathComponent(id.uuidString).appendingPathComponent("job.json")
        return try decodeMetadata(from: url, expectedID: id)
    }

    /// Classifies a metadata read error into confirmed corruption vs transient I/O / permission outage (H10-01).
    static func isConfirmedMetadataCorruption(_ error: Error) -> Bool {
        if let attErr = error as? FeedbackAttachmentError {
            return attErr == .invalid || attErr == .tooLarge
        }
        if error is DecodingError { return true }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            if ns.code == NSFileReadNoSuchFileError || ns.code == NSFileReadUnsupportedSchemeError || ns.code == NSFileReadTooLargeError {
                return true
            }
            if ns.code == NSFileReadNoPermissionError { return false }
        }
        if ns.domain == NSPOSIXErrorDomain {
            let code = Int32(ns.code)
            if code == ENOENT || code == EISDIR || code == ENOTDIR || code == ELOOP {
                return true
            }
            if code == EACCES || code == EPERM || code == EIO || code == EBUSY || code == EMFILE || code == ENFILE || code == EAGAIN || code == ESTALE {
                return false
            }
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return isConfirmedMetadataCorruption(underlying)
        }
        return false
    }

    /// Inspects an incident's job folder without touching `document.txt`, distinguishing absent,
    /// valid loaded metadata, confirmed journal corruption, and transient I/O/permission failures (H10-01).
    static func inspectMetadata(_ id: UUID) -> FeedbackAttachmentMetadataInspection {
        let folderURL = root.appendingPathComponent(id.uuidString, isDirectory: true)
        var st = stat()
        let exists = folderURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        if !exists {
            let err = errno
            if err == ENOENT { return .absent }
            return .transientIOError(NSError(domain: NSPOSIXErrorDomain, code: Int(err)))
        }
        do {
            return .loaded(try loadMetadata(id))
        } catch {
            if isConfirmedMetadataCorruption(error) {
                return .corruptJournal
            }
            return .transientIOError(error)
        }
    }

    /// Distinguishes an absent job folder from a corrupt or temporarily unreadable `job.json` WITHOUT touching `document.txt`.
    static func loadMetadataIfPresent(_ id: UUID) throws -> Self? {
        switch inspectMetadata(id) {
        case .absent:
            return nil
        case .loaded(let job):
            return job
        case .corruptJournal:
            throw FeedbackAttachmentError.unreadableJournal
        case .transientIOError:
            throw FeedbackAttachmentError.transientReadError
        }
    }

    /// Loads a persisted job for explicit reuse of an intact, verified recovery ZIP under the
    /// cross-process journal lock WITHOUT decoding `document.txt` (so a damaged non-UTF-8 source
    /// sidecar never blocks reviewing or uploading a verified saved archive — Q35-05).
    static func loadVerifiedReuseMetadata(
        _ id: UUID,
        expectedKey: String,
        expectedRevision: Int,
        expectedFingerprint: String,
        expectedSharePublic: Bool,
        expectedIncludeDiagnostics: Bool,
        expectedNotes: String,
        expectedCustomDiagnosticsDigest: String?,
        expectedZipSHA256: String
    ) -> Self? {
        return try? FeedbackAttachmentJournalLock.withLock(root: Self.root, createRoot: false) {
            guard let job = try loadMetadataIfPresent(id),
                  job.key == expectedKey,
                  job.effectiveRevision == expectedRevision,
                  job.fingerprint == expectedFingerprint,
                  (job.sharePublic ?? false) == expectedSharePublic,
                  job.includeDiagnostics == expectedIncludeDiagnostics,
                  (!expectedIncludeDiagnostics || job.notes == expectedNotes),
                  job.customDiagnosticsSHA256 == expectedCustomDiagnosticsDigest,
                  job.zipSHA256 == expectedZipSHA256,
                  FileManager.default.fileExists(atPath: job.zip.path) else {
                return nil
            }
            _ = try job.readVerifiedZIP()
            return job
        }
    }

    /// Loads full job including externalized `document.txt` (or legacy embedded `"document"` on demand).
    static func load(_ id: UUID) throws -> Self {
        var job = try loadMetadata(id)
        var st = stat()
        let docExists = job.documentFile.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        if docExists {
            let docData = try BoundedFileReader.read(job.documentFile, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true)
            guard let text = String(data: docData, encoding: .utf8) else {
                throw FeedbackAttachmentError.invalid
            }
            job.document = text
        } else {
            let legacyDoc: String? = try autoreleasepool {
                let data = try BoundedFileReader.read(job.metadataFile, maxBytes: 32 * 1024 * 1024, rejectSymlink: true)
                return try JSONDecoder().decode(LegacyEmbeddedDocumentOnly.self, from: data).document
            }
            if let legacyDoc {
                job.document = legacyDoc
            }
        }
        return job
    }

    /// Distinguishes an absent job folder from a corrupt, oversized, or unreadable full journal.
    static func loadIfPresent(_ id: UUID) throws -> Self? {
        let folderURL = root.appendingPathComponent(id.uuidString, isDirectory: true)
        var st = stat()
        let exists = folderURL.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        if !exists {
            if errno == ENOENT { return nil }
            throw FeedbackAttachmentError.unreadableJournal
        }
        do {
            return try load(id)
        } catch {
            throw FeedbackAttachmentError.unreadableJournal
        }
    }

    func save(writeDocument: Bool = true) throws {
        try validateMetadata()
        try FeedbackAttachmentJournalLock.withLock(root: Self.root, createRoot: true) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            if writeDocument {
                try PrivateFileWriter.writeAtomic(Data(document.utf8), to: documentFile)
            } else if FileManager.default.fileExists(atPath: metadataFile.path) {
                // Never silently drop a legacy inline document; migrate to document.txt and fail on error (S2-03).
                try Self.migrateLegacyEmbeddedDocumentIfNeeded(folder: folder)
            }
            let encoded = try JSONEncoder().encode(self)
            guard encoded.count <= Self.maxMetadataBytes else { throw FeedbackAttachmentError.tooLarge }
            try PrivateFileWriter.writeAtomic(encoded, to: metadataFile, durable: true)
        }
        Self.postJobsDidChange(incidentID: incident.id)
    }

    /// Atomic compare-and-swap metadata update that NEVER recreates a deleted job folder
    /// and never overwrites a newer key/revision.
    @discardableResult
    static func updateMetadataCAS(
        incident id: UUID,
        expectedKey: String,
        expectedRevision: Int? = nil,
        allowRevoked: Bool = false,
        migrateLegacyDocument: Bool = true,
        mutate: (inout FeedbackAttachmentJob) throws -> Bool
    ) throws -> FeedbackAttachmentJob? {
        let updated: FeedbackAttachmentJob? = try FeedbackAttachmentJournalLock.withLock(root: Self.root) {
            guard var current = try loadMetadataIfPresent(id) else { return nil }
            guard current.key == expectedKey else { return nil }
            if let expectedRevision, current.effectiveRevision != expectedRevision { return nil }
            if !allowRevoked && current.effectiveUploadState == .revoked { return nil }
            if !allowRevoked {
                if migrateLegacyDocument {
                    // Migrate legacy embedded document to a verified UTF-8 document.txt before dropping it
                    // from job.json. If migration fails (e.g. corrupt sidecar or directory at sidecar path),
                    // preserve the inline legacy document or abort if rereading fails (S2-03, R40 F-03).
                    do {
                        try migrateLegacyEmbeddedDocumentIfNeeded(folder: current.folder)
                    } catch {
                        if let legacyInline = try readLegacyEmbeddedDocument(in: current.folder) {
                            current.preservedInlineLegacyDocument = legacyInline
                        } else {
                            throw error
                        }
                    }
                } else if !hasReadableDocumentSidecar(in: current.folder) {
                    // Nonterminal metadata rewrite without migration (e.g., pending deletion on first 404):
                    // preserve the inline legacy document until a verified sidecar exists or deletion confirms;
                    // propagate any read failure so the rewrite aborts instead of dropping inline data (S2-03, H06, R40 F-03).
                    current.preservedInlineLegacyDocument = try readLegacyEmbeddedDocument(in: current.folder)
                }
            }
            guard try mutate(&current) else { return current }
            // QS-03: Require a receipt whenever persisting a confirmed `.uploaded` state.
            if current.uploadState == .uploaded && current.receipt == nil {
                throw FeedbackAttachmentError.invalid
            }
            current.revision = try current.checkedNextRevision()
            try current.validateMetadata()
            // Double-check folder still exists (never recreate a deleted folder).
            var st = stat()
            let folderExists = current.folder.withUnsafeFileSystemRepresentation { p -> Bool in
                guard let p else { return false }
                return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
            }
            guard folderExists else { return nil }
            let encoded = try JSONEncoder().encode(current)
            let sizeLimit = current.preservedInlineLegacyDocument != nil ? (32 * 1024 * 1024) : Self.maxMetadataBytes
            guard encoded.count <= sizeLimit else { throw FeedbackAttachmentError.tooLarge }
            try PrivateFileWriter.writeAtomic(encoded, to: current.metadataFile, durable: true)
            return current
        }
        if updated != nil { Self.postJobsDidChange(incidentID: id) }
        return updated
    }

    func readVerifiedZIP() throws -> Data {
        let bytes: Data
        do {
            bytes = try BoundedFileReader.read(zip, maxBytes: Self.maxArchiveBytes, rejectSymlink: true)
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            throw FeedbackAttachmentError.tooLarge
        }
        guard !bytes.isEmpty else { throw FeedbackAttachmentError.tampered }
        let actualSHA = FeedbackAttachmentClient.digest(bytes)
        if let expectedSize = zipSize, bytes.count != expectedSize {
            throw FeedbackAttachmentError.tampered
        }
        if let expectedSHA = zipSHA256, actualSHA != expectedSHA {
            throw FeedbackAttachmentError.tampered
        }
        // R40 F-06: When an uploaded receipt exists, verify the local archive bytes (and journal
        // size/digest if recorded) against the receipt itself so Copy/Save/upload can NEVER cite
        // a different remote archive than the local ZIP on disk.
        if let receipt {
            guard bytes.count == receipt.size, actualSHA == receipt.sha256 else {
                throw FeedbackAttachmentError.tampered
            }
            if let expectedSize = zipSize, expectedSize != receipt.size {
                throw FeedbackAttachmentError.tampered
            }
            if let expectedSHA = zipSHA256, expectedSHA != receipt.sha256 {
                throw FeedbackAttachmentError.tampered
            }
        }
        return bytes
    }

    static func prepare(
        _ draft: IncidentDraft,
        zip: URL,
        expectedZipSHA256: String? = nil,
        deadline: Date? = nil,
        shouldCancel: (() -> Bool)? = nil,
        shouldAbortBeforeCommit: (() -> Bool)? = nil,
        tryBeginCommit: (() -> Result<Void, Error>)? = nil
    ) throws -> Self {
        if shouldCancel?() == true { throw CancellationError() }
        if let deadline, Date() >= deadline { throw FeedbackAttachmentError.timedOut }
        // Q30-01: Never prune the active input incident's own recovery folder before reading its ZIP!
        try pruneExpiredThrowing(deadline: deadline, shouldCancel: shouldCancel, excludingIncidentID: draft.incident.id)
        if shouldCancel?() == true { throw CancellationError() }
        if let deadline, Date() >= deadline { throw FeedbackAttachmentError.timedOut }
        if shouldAbortBeforeCommit?() == true { throw FeedbackAttachmentError.busy }
        let candidateBytes: Data
        do {
            candidateBytes = try BoundedFileReader.read(zip, maxBytes: maxArchiveBytes, rejectSymlink: true, shouldCancel: shouldCancel)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CocoaError where error.code == .userCancelled {
            throw CancellationError()
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            throw FeedbackAttachmentError.tooLarge
        }
        if shouldCancel?() == true { throw CancellationError() }
        if let deadline, Date() >= deadline { throw FeedbackAttachmentError.timedOut }
        guard !candidateBytes.isEmpty else { throw FeedbackAttachmentError.invalid }
        let candidateSHA = FeedbackAttachmentClient.digest(candidateBytes)
        if let expectedZipSHA256, candidateSHA != expectedZipSHA256 {
            throw FeedbackAttachmentError.tampered
        }
        let candidateSize = candidateBytes.count
        let fingerprint = draft.attachmentFingerprint ?? FeedbackAttachmentClient.digest(Data((draft.materialContext?.document ?? "").utf8) + Data(draft.report.utf8))

        let prepared: FeedbackAttachmentJob = try FeedbackAttachmentJournalLock.withLock(
            root: Self.root,
            createRoot: true,
            deadline: deadline,
            shouldCancel: shouldCancel
        ) {
            func checkPreCommitGate() throws {
                if let tryBeginCommit {
                    try tryBeginCommit().get()
                } else {
                    if shouldCancel?() == true { throw CancellationError() }
                    if let deadline, Date() >= deadline { throw FeedbackAttachmentError.timedOut }
                    if shouldAbortBeforeCommit?() == true { throw FeedbackAttachmentError.busy }
                }
            }

            // R40 F-04 & F-14: Stage and verify the ENTIRE replacement generation in a private
            // sibling directory before atomically swapping it into `job.folder` via `RENAME_SWAP`,
            // so a crash or disk-full error after any component write leaves the original staged
            // folder intact and repairable on retry.
            func repairMissingStagedZIP(_ job: inout FeedbackAttachmentJob) throws -> FeedbackAttachmentJob {
                job.fingerprint = fingerprint
                job.zipSHA256 = candidateSHA
                job.zipSize = candidateSize
                job.notes = draft.notes
                job.notesAutoGenerated = draft.isUsingAutoGeneratedDefaultNotes
                job.sourceFormat = draft.materialContext?.sourceFormat ?? job.sourceFormat
                job.windowScope = draft.materialContext?.windowScope ?? job.windowScope
                job.startLineOffset = draft.materialContext?.startLineOffset ?? job.startLineOffset
                job.startLineUnknown = draft.materialContext?.startLineUnknown ?? job.startLineUnknown
                job.provenance = draft.materialContext?.provenance ?? job.provenance
                job.revision = try job.checkedNextRevision()
                try job.validateMetadata()
                try job.validatePostUploadMetadataBudget()
                let encoded = try JSONEncoder().encode(job)
                guard encoded.count <= maxMetadataBytes else { throw FeedbackAttachmentError.tooLarge }

                let existingCustomDiagData: Data?
                if job.hasCustomDiagnosticsSidecar == true,
                   FileManager.default.fileExists(atPath: job.diagnosticsFile.path) {
                    existingCustomDiagData = try BoundedFileReader.read(
                        job.diagnosticsFile,
                        maxBytes: maxMetadataBytes,
                        rejectSymlink: true
                    )
                } else {
                    existingCustomDiagData = nil
                }

                let repairStage = Self.root.appendingPathComponent(
                    ".repair-\(draft.incident.id.uuidString)-\(UUID().uuidString)",
                    isDirectory: true
                )
                try FileManager.default.createDirectory(
                    at: repairStage,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
                var swapped = false
                defer {
                    try? FileManager.default.removeItem(at: repairStage)
                }

                let stageDoc = repairStage.appendingPathComponent("document.txt")
                let stageDiag = repairStage.appendingPathComponent("diagnostics.txt")
                let stageZip = repairStage.appendingPathComponent("reproduction.zip")
                let stageMeta = repairStage.appendingPathComponent("job.json")

                try beforeRepairComponentWriteForTesting?("document")
                try PrivateFileWriter.writeAtomic(Data(job.document.utf8), to: stageDoc)
                if let existingCustomDiagData {
                    try beforeRepairComponentWriteForTesting?("diagnostics")
                    try PrivateFileWriter.writeAtomic(existingCustomDiagData, to: stageDiag)
                }
                try beforeRepairComponentWriteForTesting?("zip")
                try PrivateFileWriter.writeAtomic(candidateBytes, to: stageZip)
                try beforeRepairComponentWriteForTesting?("metadata")
                try PrivateFileWriter.writeAtomic(encoded, to: stageMeta, durable: true)

                // Verify complete round-trip readability in staging before atomic publication.
                let verifiedMeta = try decodeMetadata(from: stageMeta, expectedID: draft.incident.id)
                let verifiedDoc = try BoundedFileReader.read(stageDoc, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true)
                guard String(data: verifiedDoc, encoding: .utf8) == job.document else { throw FeedbackAttachmentError.invalid }
                if let existingCustomDiagData {
                    let verifiedDiag = try BoundedFileReader.read(stageDiag, maxBytes: maxMetadataBytes, rejectSymlink: true)
                    guard verifiedDiag == existingCustomDiagData else { throw FeedbackAttachmentError.invalid }
                }
                let verifiedZip = try BoundedFileReader.read(stageZip, maxBytes: maxArchiveBytes, rejectSymlink: true)
                guard verifiedZip.count == candidateSize,
                      FeedbackAttachmentClient.digest(verifiedZip) == candidateSHA,
                      verifiedMeta.key == job.key else {
                    throw FeedbackAttachmentError.invalid
                }

                try beforeRepairComponentWriteForTesting?("swap")
                try checkPreCommitGate()

                let swapRC: Int32 = repairStage.withUnsafeFileSystemRepresentation { src in
                    guard let src else { errno = EINVAL; return -1 }
                    return job.folder.withUnsafeFileSystemRepresentation { dst in
                        guard let dst else { errno = EINVAL; return -1 }
                        return Darwin.renamex_np(src, dst, UInt32(RENAME_SWAP))
                    }
                }
                guard swapRC == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                swapped = true
                _ = swapped
                let reloaded = try load(draft.incident.id)
                _ = try reloaded.readVerifiedZIP()
                return reloaded
            }

            // Q35-05: When reusing an intact, verified recovery ZIP after a missing or damaged
            // `document.txt` sidecar, inspect metadata first under the journal lock without
            // decoding `document.txt`. Normal live-document prepares still load the full job
            // so `previous.document` stays populated and verified for retry uploads.
            if var previous = draft.restoredSourceDocumentMissing
                ? try loadMetadataIfPresent(draft.incident.id)
                : try loadIfPresent(draft.incident.id) {
                // Only reuse an existing persisted ZIP when diagnostics/notes inputs ALSO match what
                // was archived inside `diagnostics.txt` and no deletion is pending (Q9-02, Q9-04).
                let diagnosticsInputsMatch = previous.includeDiagnostics == draft.includeDiagnostics
                    && (!previous.includeDiagnostics || (previous.notes == draft.notes && previous.customDiagnosticsSHA256 == draft.customDiagnosticsDigest))
                let keyMatchesForMissingSourceReuse = !draft.restoredSourceDocumentMissing
                    || (draft.preparedAttachmentJobKey == previous.key && draft.attachmentZipSHA256 == previous.zipSHA256)
                if previous.fingerprint == fingerprint
                    && keyMatchesForMissingSourceReuse
                    && (previous.sharePublic ?? false) == draft.shareAttachment
                    && diagnosticsInputsMatch
                    && previous.uncertainDeletionRequestedAt == nil {
                    if FileManager.default.fileExists(atPath: previous.zip.path) {
                        beforeExistingJobZipVerifyForTesting?()
                        let verified = try previous.readVerifiedZIP()
                        var changed = false
                        if previous.zipSHA256 == nil || previous.zipSize == nil {
                            previous.zipSHA256 = FeedbackAttachmentClient.digest(verified)
                            previous.zipSize = verified.count
                            changed = true
                        }
                        if previous.notes != draft.notes {
                            previous.notes = draft.notes
                            changed = true
                        }
                        let desiredAutoGen = draft.isUsingAutoGeneratedDefaultNotes
                        if previous.notesAutoGenerated != desiredAutoGen {
                            previous.notesAutoGenerated = desiredAutoGen
                            changed = true
                        }
                        if changed {
                            // R40 F-14: Atomically claim commit permission against the timeout/cancel
                            // gate BEFORE migrating legacy data or rewriting existing metadata.
                            try checkPreCommitGate()
                            // Explicitly migrate any legacy embedded document before writing compact job.json.
                            try migrateLegacyEmbeddedDocumentIfNeeded(folder: previous.folder)
                            previous.revision = try previous.checkedNextRevision()
                            try previous.validateMetadata()
                            try previous.validatePostUploadMetadataBudget()
                            let encoded = try JSONEncoder().encode(previous)
                            guard encoded.count <= maxMetadataBytes else { throw FeedbackAttachmentError.tooLarge }
                            try PrivateFileWriter.writeAtomic(encoded, to: previous.metadataFile, durable: true)
                        } else {
                            try previous.validatePostUploadMetadataBudget()
                            try checkPreCommitGate()
                        }
                        return previous
                    } else if previous.effectiveUploadState == .staged && previous.receipt == nil {
                        // Rebuilding a missing staged ZIP requires a readable source document.
                        guard let fullPrevious = try loadIfPresent(draft.incident.id) else {
                            throw FeedbackAttachmentError.unreadableJournal
                        }
                        var repairable = fullPrevious
                        return try repairMissingStagedZIP(&repairable)
                    } else {
                        throw FeedbackAttachmentError.tampered
                    }
                }
                // Explicit local replacement path for legacy `.staged` jobs missing their ZIP whose
                // original `provenance` was not persisted yet, strictly requiring `.staged`, no
                // receipt, no pending deletion, no existing ZIP, matching key, and identical inputs (Q24-08, Q28-08).
                if previous.provenance == nil
                    && previous.effectiveUploadState == .staged
                    && previous.receipt == nil
                    && previous.uncertainDeletionRequestedAt == nil
                    && !FileManager.default.fileExists(atPath: previous.zip.path)
                    && (draft.preparedAttachmentJobKey == nil || draft.preparedAttachmentJobKey == previous.key)
                    && (previous.sharePublic ?? false) == draft.shareAttachment
                    && diagnosticsInputsMatch
                    && (previous.resourceCount ?? 0) == draft.attachmentResources.count,
                   var fullPrevious = try loadIfPresent(draft.incident.id),
                   fullPrevious.document == (draft.materialContext?.document ?? "") {
                    return try repairMissingStagedZIP(&fullPrevious)
                }
                // Retain any already prepared/uploaded revision and its delete capability rather than overwriting it.
                throw FeedbackAttachmentError.existingJobConflict
            }

            let root = Self.root
            let activeCount = (try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))
                .filter { UUID(uuidString: $0.lastPathComponent) != nil }.count
            guard activeCount < 100 else { throw FeedbackAttachmentError.capacityReached }

            let key = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
            let documentText = draft.materialContext?.document ?? ""
            let customDiagPayload: Data?
            if draft.includeDiagnostics, let edited = draft.customDiagnostics {
                let bytes = Data(edited.utf8)
                guard bytes.count <= maxMetadataBytes else { throw FeedbackAttachmentError.tooLarge }
                customDiagPayload = bytes
            } else {
                customDiagPayload = nil
            }
            let job = Self(
                incident: draft.incident,
                notes: draft.notes,
                includeDiagnostics: draft.includeDiagnostics,
                document: documentText,
                displayName: draft.documentName,
                fingerprint: fingerprint,
                key: key,
                sharePublic: draft.shareAttachment,
                zipSHA256: candidateSHA,
                zipSize: candidateSize,
                uploadState: .staged,
                revision: 1,
                mode: draft.materialContext?.mode ?? "document",
                hasCustomDiagnosticsSidecar: customDiagPayload != nil,
                linkedIssueNumber: nil,
                resourceCount: draft.attachmentResources.count,
                customDiagnosticsSHA256: customDiagPayload.map { FeedbackAttachmentClient.digest($0) },
                sourceFormat: draft.materialContext?.sourceFormat,
                windowScope: draft.materialContext?.windowScope,
                startLineOffset: draft.materialContext?.startLineOffset,
                startLineUnknown: draft.materialContext?.startLineUnknown,
                provenance: draft.materialContext?.provenance,
                notesAutoGenerated: draft.isUsingAutoGeneratedDefaultNotes
            )

            // Stage a complete private job directory atomically before exposing it under the incident UUID.
            let staging = root.appendingPathComponent(".staging-\(draft.incident.id.uuidString)-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var committed = false
            defer { if !committed { try? FileManager.default.removeItem(at: staging) } }

            let stagedDoc = staging.appendingPathComponent("document.txt")
            let stagedDiag = staging.appendingPathComponent("diagnostics.txt")
            let stagedZip = staging.appendingPathComponent("reproduction.zip")
            let stagedMeta = staging.appendingPathComponent("job.json")

            try PrivateFileWriter.writeAtomic(Data(documentText.utf8), to: stagedDoc)
            if let customDiagPayload {
                try PrivateFileWriter.writeAtomic(customDiagPayload, to: stagedDiag)
            }
            try PrivateFileWriter.writeAtomic(candidateBytes, to: stagedZip)
            try job.validatePostUploadMetadataBudget()
            let metaData = try JSONEncoder().encode(job)
            guard metaData.count <= maxMetadataBytes else { throw FeedbackAttachmentError.tooLarge }
            try PrivateFileWriter.writeAtomic(metaData, to: stagedMeta, durable: true)

            // Verify round-trip readability in staging before making the directory live.
            let verifiedMeta = try decodeMetadata(from: stagedMeta, expectedID: draft.incident.id)
            let verifiedDoc = try BoundedFileReader.read(stagedDoc, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true)
            guard String(data: verifiedDoc, encoding: .utf8) == documentText else { throw FeedbackAttachmentError.invalid }
            if let customDiagPayload {
                let verifiedDiag = try BoundedFileReader.read(stagedDiag, maxBytes: maxMetadataBytes, rejectSymlink: true)
                guard verifiedDiag == customDiagPayload else { throw FeedbackAttachmentError.invalid }
            }
            let verifiedZip = try BoundedFileReader.read(stagedZip, maxBytes: maxArchiveBytes, rejectSymlink: true)
            guard verifiedZip.count == candidateSize, FeedbackAttachmentClient.digest(verifiedZip) == candidateSHA,
                  verifiedMeta.key == key else { throw FeedbackAttachmentError.invalid }

            // Re-check cancellation, deadline, and revocation generation atomically inside the journal lock right before publishing (H6-07, Q16-07, R40 F-14).
            try checkPreCommitGate()

            try FileManager.default.moveItem(at: staging, to: job.folder)
            committed = true
            return try load(draft.incident.id)
        }
        Self.postJobsDidChange(incidentID: draft.incident.id)
        return prepared
    }

    /// Removes confirmed-expired unlinked jobs, revoked jobs, or stale explicitly `.staged` folders
    /// without destroying linked capabilities or uncertain reconciliation keys.
    static func pruneExpired(now: Date = Date()) {
        try? pruneExpiredThrowing(now: now, deadline: nil, shouldCancel: nil)
    }

    private static func pruneExpiredThrowing(
        now: Date = Date(),
        deadline: Date?,
        shouldCancel: (() -> Bool)?,
        excludingIncidentID: UUID? = nil
    ) throws {
        var removedAny = false
        try FeedbackAttachmentJournalLock.withLock(root: Self.root, deadline: deadline, shouldCancel: shouldCancel) {
            guard FileManager.default.fileExists(atPath: root.path),
                  let children = try? FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
                  ) else { return }
            for child in children {
                let name = child.lastPathComponent
                if name.hasPrefix(".staging-") {
                    if let vals = try? child.resourceValues(forKeys: [.contentModificationDateKey]),
                       let date = vals.contentModificationDate, date < now.addingTimeInterval(-3600) {
                        try? FileManager.default.removeItem(at: child)
                    }
                    continue
                }
                if (name.hasPrefix(".send-lease-") || name.hasPrefix(".assoc-lease-")), name.hasSuffix(".lock") {
                    // R46 F-16: Safely sweep any crash-orphaned lease lock files ONLY after
                    // acquiring a non-blocking exclusive flock and verifying fd/path inode identity,
                    // so active cross-process locks are never unlinked.
                    if Self.unlinkIdleLeaseFileIfUnheld(at: child) {
                        removedAny = true
                    }
                    continue
                }
                if name.hasPrefix(".repair-") {
                    // R41 F-15: Clean up stale interrupted `.repair-<incidentUUID>-<nonceUUID>`
                    // directories under the journal lock after the grace interval while preserving
                    // any sole recoverable copy whose live UUID folder is absent/unreadable.
                    if let repairIncidentID = Self.parseRepairDirectoryIncidentID(name) {
                        if let excludingIncidentID, repairIncidentID == excludingIncidentID { continue }
                        if let vals = try? child.resourceValues(forKeys: [.contentModificationDateKey]),
                           let date = vals.contentModificationDate, date < now.addingTimeInterval(-3600) {
                            let liveReadable = (try? loadMetadata(repairIncidentID)) != nil
                            let repairMeta = try? decodeMetadata(
                                from: child.appendingPathComponent("job.json"),
                                expectedID: repairIncidentID
                            )
                            let repairExpiredOrRevoked: Bool = {
                                guard let repairMeta else { return true }
                                if repairMeta.effectiveUploadState == .revoked { return true }
                                let hasPending = repairMeta.associationPendingIssueNumber != nil
                                    && (repairMeta.associationPendingReceiptID == nil || repairMeta.associationPendingReceiptID == repairMeta.receipt?.id)
                                if repairMeta.linked || hasPending { return false }
                                if let receipt = repairMeta.receipt {
                                    return Date(timeIntervalSince1970: TimeInterval(receipt.expires_at)) < now.addingTimeInterval(-3600)
                                }
                                if repairMeta.effectiveUploadState == .staged {
                                    let anchor = max(repairMeta.created, repairMeta.stagedRetryAt ?? repairMeta.created)
                                    return anchor < now.addingTimeInterval(-7 * 86400)
                                }
                                return false
                            }()
                            if liveReadable || repairExpiredOrRevoked {
                                try? FileManager.default.removeItem(at: child)
                                removedAny = true
                            }
                        }
                    }
                    continue
                }
                guard let id = UUID(uuidString: name) else { continue }
                if let excludingIncidentID, id == excludingIncidentID { continue }
                guard let job = try? loadMetadata(id) else { continue }
                let hasPendingAssociation = job.associationPendingIssueNumber != nil
                    && (job.associationPendingReceiptID == nil || job.associationPendingReceiptID == job.receipt?.id)
                let shouldRemove: Bool
                if job.effectiveUploadState == .revoked {
                    shouldRemove = true
                } else if job.linked || hasPendingAssociation {
                    // Linked or association-pending attachments keep their deletion credentials until
                    // confirmed revocation or authoritative reconciliation (F-02).
                    shouldRemove = false
                } else if let receipt = job.receipt {
                    // Only prune unlinked receipts after server expiry has clearly elapsed (1h grace buffer).
                    let expiry = Date(timeIntervalSince1970: TimeInterval(receipt.expires_at))
                    shouldRemove = expiry < now.addingTimeInterval(-3600)
                } else if job.effectiveUploadState == .staged {
                    let retryAnchor = max(job.created, job.stagedRetryAt ?? job.created)
                    shouldRemove = retryAnchor < now.addingTimeInterval(-7 * 86400)
                } else {
                    // Keep `.uploading` / `.uncertain` (including legacy receipt-less jobs) so deletion can reconcile.
                    shouldRemove = false
                }
                if shouldRemove {
                    try? FileManager.default.removeItem(at: child)
                    removedAny = true
                }
            }
        }
        if removedAny { postJobsDidChange() }
    }

    /// Full per-folder metadata scan distinguishing loaded jobs, temporarily unreadable folders,
    /// confirmed corrupt folders, and a root directory listing failure (distinct from an absent/empty root) (H10-41, Q11-14, H11-17, H11-18).
    static func scanAllMetadata() -> FeedbackAttachmentMetadataScanResult {
        var st = stat()
        let rootExists = root.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        if !rootExists {
            let err = errno
            if err == ENOENT {
                return FeedbackAttachmentMetadataScanResult(jobs: [], unreadableIncidentIDs: [], corruptIncidentIDs: [], rootError: nil)
            }
            return FeedbackAttachmentMetadataScanResult(
                jobs: [],
                unreadableIncidentIDs: [],
                corruptIncidentIDs: [],
                rootError: NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            )
        }
        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        } catch {
            let ns = error as NSError
            let isAbsent = (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError)
                || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
                || ((ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOENT) } ?? false)
            return FeedbackAttachmentMetadataScanResult(
                jobs: [],
                unreadableIncidentIDs: [],
                corruptIncidentIDs: [],
                rootError: isAbsent ? nil : error
            )
        }
        var seenIDs = Set<UUID>()
        var jobs: [Self] = []
        var unreadable: [UUID] = []
        var corrupt: [UUID] = []
        for child in children {
            guard let id = UUID(uuidString: child.lastPathComponent),
                  seenIDs.insert(id).inserted else { continue }
            switch inspectMetadata(id) {
            case .loaded(let job):
                jobs.append(job)
            case .transientIOError:
                unreadable.append(id)
            case .corruptJournal:
                corrupt.append(id)
            case .absent:
                break
            }
        }
        return FeedbackAttachmentMetadataScanResult(
            jobs: jobs.sorted { $0.created > $1.created },
            unreadableIncidentIDs: unreadable.sorted { $0.uuidString < $1.uuidString },
            corruptIncidentIDs: corrupt.sorted { $0.uuidString < $1.uuidString },
            rootError: nil
        )
    }

    /// Lightweight listing for startup restoration and the upload manager UI (retains zero document text).
    static func allMetadata() -> [Self] {
        scanAllMetadata().jobs
    }

    static func all() -> [Self] {
        let children = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return children.prefix(100)
            .compactMap { UUID(uuidString: $0.lastPathComponent).flatMap { try? load($0) } }
            .sorted { $0.created > $1.created }
    }

    func draft() -> IncidentDraft {
        var resolvedDocument: String? = document.isEmpty ? nil : document
        if resolvedDocument == nil {
            if FileManager.default.fileExists(atPath: documentFile.path),
               let docData = try? BoundedFileReader.read(documentFile, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true),
               let text = String(data: docData, encoding: .utf8) {
                resolvedDocument = text
            } else if let legacyDoc: String = autoreleasepool(invoking: {
                guard let data = try? BoundedFileReader.read(metadataFile, maxBytes: 32 * 1024 * 1024, rejectSymlink: true) else { return nil }
                return (try? JSONDecoder().decode(LegacyEmbeddedDocumentOnly.self, from: data))?.document
            }) {
                resolvedDocument = legacyDoc
            }
        }
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = includeDiagnostics
        draft.adoptTransferredNotes(notes, isAutoGeneratedDefault: notesAutoGenerated, preserveExactText: true)
        if includeDiagnostics {
            if hasCustomDiagnosticsSidecar == true {
                if let diagData = try? BoundedFileReader.read(diagnosticsFile, maxBytes: Self.maxMetadataBytes, rejectSymlink: true),
                   let diagText = String(data: diagData, encoding: .utf8),
                   (customDiagnosticsSHA256 == nil || FeedbackAttachmentClient.digest(diagData) == customDiagnosticsSHA256) {
                    draft.customDiagnostics = diagText
                } else {
                    // Default to exclusion when saved edited diagnostics are unavailable OR tampered/truncated
                    // (even if still valid UTF-8) and require explicit review before re-including (S2-04, H07, H14-19).
                    draft.customDiagnostics = nil
                    draft.includeDiagnostics = false
                    draft.requiresDiagnosticsReview = true
                }
            } else if hasCustomDiagnosticsSidecar == nil {
                // Legacy jobs created before custom diagnostics persistence may differ from default incident.report;
                // default to exclusion until explicitly reviewed (S2-04, H07).
                draft.includeDiagnostics = false
                draft.requiresDiagnosticsReview = true
            }
        }
        let resolvedFormat = sourceFormat ?? FeedbackDocumentFormat.infer(from: nil, displayName: displayName)
        let resolvedWindowScope = windowScope ?? .unknown
        let resolvedStartLineUnknown = resolvedWindowScope == .unknown ? true : (startLineUnknown ?? false)
        let resolvedStartLineOffset = resolvedStartLineUnknown ? 0 : max(0, startLineOffset ?? 0)
        // Q29-22: Distinguish a genuinely missing `document.txt` + legacy field from a real
        // zero-byte source file so restoration NEVER fabricates an empty document and reports
        // a newly built zero-byte ZIP as ready when both `document.txt` and `reproduction.zip` are gone.
        let hasVerifiedZipOnDisk = FileManager.default.fileExists(atPath: zip.path)
            && (try? readVerifiedZIP()) != nil
        if let resolvedDocument {
            draft.materialContext = FeedbackMaterialContext(
                document: resolvedDocument,
                sample: nil,
                originalURL: nil,
                provenance: provenance ?? "restored-feedback-draft",
                displayName: displayName,
                startLineOffset: resolvedStartLineOffset,
                mode: effectiveMode,
                sourceFormat: resolvedFormat,
                windowScope: resolvedWindowScope,
                startLineUnknown: resolvedStartLineUnknown
            )
            draft.restoredSourceDocumentMissing = false
        } else {
            draft.materialContext = FeedbackMaterialContext(
                document: nil,
                sample: nil,
                originalURL: nil,
                provenance: provenance ?? "restored-feedback-draft",
                displayName: displayName,
                startLineOffset: resolvedStartLineOffset,
                mode: effectiveMode,
                sourceFormat: resolvedFormat,
                windowScope: resolvedWindowScope,
                startLineUnknown: resolvedStartLineUnknown
            )
            draft.restoredSourceDocumentMissing = true
            if hasVerifiedZipOnDisk {
                // H30-05: Keep an intact, integrity-verified saved reproduction.zip reviewable and
                // explicitly reusable even when `document.txt` sidecar is missing!
                draft.includeDocument = true
            } else {
                draft.includeDocument = false
            }
        }
        draft.attachmentURL = hasVerifiedZipOnDisk ? zip : nil
        draft.attachmentZipVerified = hasVerifiedZipOnDisk
        draft.restoredUpload = true
        draft.preparedAttachmentJobKey = key
        draft.attachmentFingerprint = fingerprint
        draft.attachmentZipSHA256 = hasVerifiedZipOnDisk ? (zipSHA256 ?? receipt?.sha256) : nil
        draft.shareAttachment = sharePublic ?? false
        // Q35-02 & QS-07: Retain conflicted/uncertain/mismatched jobs via `preparedAttachmentJobKey`
        // for deletion, but export attachment links/references into the live draft ONLY from a
        // confirmed `.uploaded` job with matching verified ZIP, matching visibility, no receipt-ID
        // conflict, no pending deletion, no required diagnostics review, and matching diagnostic inputs.
        let canExportConfirmedReceipt = effectiveUploadState == .uploaded
            && receiptIDConflictDetected != true
            && uncertainDeletionRequestedAt == nil
            && hasVerifiedZipOnDisk
            && !draft.requiresDiagnosticsReview
            && draft.includeDiagnostics == includeDiagnostics
            && draft.customDiagnosticsDigest == customDiagnosticsSHA256
        if canExportConfirmedReceipt, let receipt {
            let receiptMatchesShare = (draft.shareAttachment && receipt.visibility == "public")
                || (!draft.shareAttachment && receipt.visibility == "private")
            if receiptMatchesShare {
                draft.uploadedAttachment = (draft.shareAttachment && receipt.visibility == "public") ? receipt.url : nil
                draft.uploadedAttachmentReference = (!draft.shareAttachment && receipt.visibility == "private") ? receipt.reference : nil
                draft.uploadedAttachmentFingerprint = fingerprint
                draft.uploadedAttachmentVisibility = receipt.visibility
                draft.uploadedAttachmentRevocationGeneration = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id)
            } else {
                draft.uploadedAttachment = nil
                draft.uploadedAttachmentReference = nil
            }
        } else {
            draft.uploadedAttachment = nil
            draft.uploadedAttachmentReference = nil
        }
        return draft
    }

    static func associate(incident: UUID, issue: Int) {
        Task {
            await FeedbackAttachmentCoordinator.shared.associate(incident: incident, issue: issue)
        }
    }

    /// Atomically verifies under the cross-process lock that the job still has the exact key,
    /// revision, `.staged` state, and no receipt before removing a local staged folder (S2-01).
    /// Parses a strictly shaped `.repair-<incidentUUID>-<nonceUUID>` basename created by `repairMissingStagedZIP`.
    private static func parseRepairDirectoryIncidentID(_ name: String) -> UUID? {
        guard name.hasPrefix(".repair-") else { return nil }
        let rest = name.dropFirst(".repair-".count)
        let parts = rest.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 10 else { return nil }
        let incidentStr = parts.prefix(5).joined(separator: "-")
        let nonceStr = parts.suffix(5).joined(separator: "-")
        guard let incidentID = UUID(uuidString: incidentStr),
              UUID(uuidString: nonceStr) != nil else {
            return nil
        }
        return incidentID
    }

    /// Removes any `.repair-<incidentUUID>-<nonceUUID>` sibling directories for an explicitly deleted job under the journal lock (R41 F-15).
    private static func removeRepairDirectoriesLocked(for incidentID: UUID) {
        guard let children = try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil) else {
            return
        }
        for child in children {
            if parseRepairDirectoryIncidentID(child.lastPathComponent) == incidentID {
                try? FileManager.default.removeItem(at: child)
            }
        }
    }

    fileprivate static func removeStagedFolderIfMatching(incident id: UUID, expectedKey: String, expectedRevision: Int) throws -> Bool {
        let removed: Bool = try FeedbackAttachmentJournalLock.withLock(root: Self.root) {
            guard let current = try loadMetadataIfPresent(id),
                  current.key == expectedKey,
                  current.effectiveRevision == expectedRevision,
                  current.effectiveUploadState == .staged,
                  current.receipt == nil else {
                return false
            }
            try FileManager.default.removeItem(at: current.folder)
            removeRepairDirectoriesLocked(for: id)
            return true
        }
        if removed { Self.postJobsDidChange(incidentID: id) }
        return removed
    }

    /// Atomically verifies under the cross-process lock that the job still matches key, expected
    /// revision (when provided), and `.revoked` before removing the folder (S2-01, QS-01).
    fileprivate static func removeRevokedFolderIfMatching(
        incident id: UUID,
        expectedKey: String,
        expectedRevision: Int? = nil
    ) throws -> Bool {
        let removed: Bool = try FeedbackAttachmentJournalLock.withLock(root: Self.root) {
            guard let current = try loadMetadataIfPresent(id),
                  current.key == expectedKey,
                  current.effectiveUploadState == .revoked else {
                return false
            }
            if let expectedRevision, current.effectiveRevision != expectedRevision {
                return false
            }
            try FileManager.default.removeItem(at: current.folder)
            removeRepairDirectoriesLocked(for: id)
            return true
        }
        if removed { Self.postJobsDidChange(incidentID: id) }
        return removed
    }

    /// R46 F-16 & R47 F-01: Verifies that `fd` still refers to the exact live regular-file inode
    /// currently linked at `url` (`st_nlink > 0`, `S_ISREG`, matching `st_dev` & `st_ino`).
    /// Both `SendLease.acquire` and `AssociationLease.acquire` re-run this check AFTER `flock`
    /// returns and loop to re-open `url` on mismatch, so a waiter blocked on an unlinked inode
    /// can never enter the critical section concurrently with a newer opener on a replacement inode.
    fileprivate static func fileDescriptorMatchesPath(_ fd: Int32, url: URL) -> Bool {
        var fdStat = stat()
        guard Darwin.fstat(fd, &fdStat) == 0,
              fdStat.st_nlink > 0,
              (fdStat.st_mode & S_IFMT) == S_IFREG else { return false }
        var pathStat = stat()
        let ok: Bool = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return Darwin.lstat(path, &pathStat) == 0
        }
        guard ok, (pathStat.st_mode & S_IFMT) == S_IFREG else { return false }
        return fdStat.st_dev == pathStat.st_dev && fdStat.st_ino == pathStat.st_ino
    }

    /// R46 F-16: Attempts a non-blocking exclusive flock on an existing lease lock file and unlinks
    /// it ONLY while holding the verified lock on that exact live inode.
    fileprivate static func unlinkIdleLeaseFileIfUnheld(at url: URL) -> Bool {
        let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, flags)
        }
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
            if errno == EINTR { continue }
            return false
        }
        defer { _ = flock(fd, LOCK_UN) }
        guard fileDescriptorMatchesPath(fd, url: url) else { return false }
        return url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return Darwin.unlink(path) == 0
        }
    }

    /// Cross-process per-incident advisory send lease (`<root>/.send-lease-<UUID>.lock`) held
    /// across POST dispatch and receipt persistence so a suspended sender cannot POST after
    /// another process discards the job, and `revoke` never discards a job while any process
    /// actively holds a send lease (QS-02). Uses coordinated lock-verify-unlink retirement so
    /// released lock files never accumulate in the journal directory (R46 F-16).
    fileprivate final class SendLease {
        private let fd: Int32
        private let url: URL
        private var released = false

        private init(fd: Int32, url: URL) {
            self.fd = fd
            self.url = url
        }

        private static func leaseURL(root: URL, incident: UUID) -> URL {
            root.appendingPathComponent(".send-lease-\(incident.uuidString).lock", isDirectory: false)
        }

        static func acquire(root: URL, incident: UUID, nonBlocking: Bool) -> SendLease? {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = leaseURL(root: root, incident: incident)
            let flags = O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW
            let op: Int32 = nonBlocking ? (LOCK_EX | LOCK_NB) : LOCK_EX
            // R47 F-01: Generous retry bound for contended lock-unlink handoffs; any waiter waking
            // on a retired inode fails `fileDescriptorMatchesPath` (`st_nlink == 0` / inode mismatch),
            // releases the stale descriptor, and re-opens the live pathname before entering.
            for _ in 0..<1024 {
                let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                    guard let path else { return -1 }
                    return Darwin.open(path, flags, mode_t(0o600))
                }
                guard fd >= 0 else { return nil }
                var locked = false
                while true {
                    if flock(fd, op) == 0 {
                        locked = true
                        break
                    }
                    if errno == EINTR { continue }
                    break
                }
                guard locked else {
                    Darwin.close(fd)
                    return nil
                }
                if FeedbackAttachmentJob.fileDescriptorMatchesPath(fd, url: url) {
                    return SendLease(fd: fd, url: url)
                }
                _ = flock(fd, LOCK_UN)
                Darwin.close(fd)
            }
            return nil
        }

        func release() {
            guard !released else { return }
            released = true
            if FeedbackAttachmentJob.fileDescriptorMatchesPath(fd, url: url) {
                url.withUnsafeFileSystemRepresentation { path in
                    guard let path else { return }
                    _ = Darwin.unlink(path)
                }
            }
            _ = flock(fd, LOCK_UN)
            Darwin.close(fd)
        }

        deinit {
            release()
        }
    }

    /// Cross-process advisory lock serializing `/objects/<id>/issue` association per receipt across
    /// multiple running app instances (R40 F-07). Uses coordinated lock-verify-unlink retirement so
    /// released lock files never accumulate in the journal directory (R46 F-16).
    internal final class AssociationLease {
        private let fd: Int32
        private let url: URL
        private var released = false

        private init(fd: Int32, url: URL) {
            self.fd = fd
            self.url = url
        }

        private static func leaseURL(root: URL, receiptID: String) -> URL {
            let safeID = receiptID.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
            let suffix = safeID.isEmpty ? "default" : String(safeID.prefix(64))
            return root.appendingPathComponent(".assoc-lease-\(suffix).lock", isDirectory: false)
        }

        /// Test seam to simulate open/flock failures on the per-receipt association lease (R41 F-03).
        static var shouldFailAcquireForTesting: ((URL, String) -> Bool)?
        /// R59 B-F13: Deterministic test barriers observing the opened inode before `flock` and
        /// retired-inode rejection before re-opening the replacement pathname.
        static var onOpenedBeforeFlockForTesting: ((URL, UInt64) -> Void)?
        static var onRetiredInodeRejectedForTesting: ((URL, UInt64) -> Void)?

        static func acquire(root: URL, receiptID: String) -> AssociationLease? {
            let url = leaseURL(root: root, receiptID: receiptID)
            if shouldFailAcquireForTesting?(url, receiptID) == true {
                return nil
            }
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let flags = O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW
            // R47 F-01: Generous retry bound for contended lock-unlink handoffs; any waiter waking
            // on a retired inode fails `fileDescriptorMatchesPath` (`st_nlink == 0` / inode mismatch),
            // releases the stale descriptor, and re-opens the live pathname before entering.
            for _ in 0..<1024 {
                let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                    guard let path else { return -1 }
                    return Darwin.open(path, flags, mode_t(0o600))
                }
                guard fd >= 0 else { return nil }
                var openedIno: UInt64 = 0
                if onOpenedBeforeFlockForTesting != nil || onRetiredInodeRejectedForTesting != nil {
                    var st = stat()
                    if Darwin.fstat(fd, &st) == 0 {
                        openedIno = UInt64(st.st_ino)
                    }
                    onOpenedBeforeFlockForTesting?(url, openedIno)
                }
                var locked = false
                while true {
                    if flock(fd, LOCK_EX) == 0 {
                        locked = true
                        break
                    }
                    if errno == EINTR { continue }
                    break
                }
                guard locked else {
                    Darwin.close(fd)
                    return nil
                }
                if FeedbackAttachmentJob.fileDescriptorMatchesPath(fd, url: url) {
                    return AssociationLease(fd: fd, url: url)
                }
                _ = flock(fd, LOCK_UN)
                Darwin.close(fd)
                onRetiredInodeRejectedForTesting?(url, openedIno)
            }
            return nil
        }

        func release() {
            guard !released else { return }
            released = true
            if FeedbackAttachmentJob.fileDescriptorMatchesPath(fd, url: url) {
                url.withUnsafeFileSystemRepresentation { path in
                    guard let path else { return }
                    _ = Darwin.unlink(path)
                }
            }
            _ = flock(fd, LOCK_UN)
            Darwin.close(fd)
        }

        deinit {
            release()
        }
    }

    fileprivate static func postJobsDidChange(incidentID: UUID? = nil) {
        let userInfo: [AnyHashable: Any]? = incidentID.map { ["incidentID": $0] }
        if Thread.isMainThread {
            NotificationCenter.default.post(name: jobsDidChange, object: nil, userInfo: userInfo)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: jobsDidChange, object: nil, userInfo: userInfo)
            }
        }
    }
}

/// Serializes upload, reconciliation, association, opened-marking, and revocation per incident UUID
/// across windows so a closed window's in-flight POST or form-open can never race Delete or revive a deleted job.
actor FeedbackAttachmentCoordinator {
    static let shared = FeedbackAttachmentCoordinator()

    private struct AcquireWaiter {
        let id: UUID
        let resumeSuccess: () -> Void
        let resumeFailure: (Error) -> Void
    }

    private final class PrepareCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private var activeQueues: [UUID: [AcquireWaiter]] = [:]
    private var busyIncidents: Set<UUID> = []
    private static let revocationGenLock = NSLock()
    private static var revocationGenerationsMap: [UUID: UInt64] = [:]
    /// Test hook invoked right after reading a `.staged` job and before acquiring the removal lock (S2-01).
    var beforeStagedRemoveHook: (() async -> Void)?
    /// Test hook invoked when a concurrent caller queues behind an active per-incident owner in `acquire(_:)` (B10-39).
    var onAcquireWaiterQueuedForTesting: ((UUID) -> Void)?
    /// QS-02 test hook invoked after 404 lookup and right BEFORE acquiring the send lease / revalidating metadata.
    var afterLookupBeforeSendLeaseHookForTesting: (() async -> Void)?
    /// QS-02 test hook invoked right AFTER acquiring the send lease and updating `lastAttemptAt`, BEFORE sending POST.
    var afterSendLeaseBeforePostHookForTesting: (() async -> Void)?

    func setBeforeStagedRemoveHookForTesting(_ hook: (() async -> Void)?) {
        beforeStagedRemoveHook = hook
    }

    func setOnAcquireWaiterQueuedForTesting(_ hook: ((UUID) -> Void)?) {
        onAcquireWaiterQueuedForTesting = hook
    }

    func setAfterLookupBeforeSendLeaseHookForTesting(_ hook: (() async -> Void)?) {
        afterLookupBeforeSendLeaseHookForTesting = hook
    }

    func setAfterSendLeaseBeforePostHookForTesting(_ hook: (() async -> Void)?) {
        afterSendLeaseBeforePostHookForTesting = hook
    }

    private static let activeUploadsLock = NSLock()
    private static var activeUploadTokens = Set<String>()

    static func isUploadActivelyRunning(incident: UUID, key: String) -> Bool {
        activeUploadsLock.lock()
        defer { activeUploadsLock.unlock() }
        return activeUploadTokens.contains("\(incident.uuidString):\(key)")
    }

    private static func markUploadActive(_ token: String, active: Bool) {
        activeUploadsLock.lock()
        if active {
            activeUploadTokens.insert(token)
        } else {
            activeUploadTokens.remove(token)
        }
        activeUploadsLock.unlock()
    }

    static func currentRevocationGeneration(for incident: UUID) -> UInt64 {
        revocationGenLock.lock()
        defer { revocationGenLock.unlock() }
        return revocationGenerationsMap[incident] ?? 0
    }

    private static func incrementRevocationGeneration(for incident: UUID) {
        revocationGenLock.lock()
        revocationGenerationsMap[incident, default: 0] &+= 1
        revocationGenLock.unlock()
    }

    internal static func advanceRevocationGenerationForTesting(for incident: UUID) {
        incrementRevocationGeneration(for: incident)
    }

    func revocationGeneration(for incident: UUID) -> UInt64 {
        Self.currentRevocationGeneration(for: incident)
    }

    private func advanceRevocationGeneration(for incident: UUID) {
        Self.incrementRevocationGeneration(for: incident)
    }

    /// Cancellation-aware per-incident serialization wait so closing a window or cancelling a
    /// queued revocation/discard/upload/association immediately unregisters its waiter and throws
    /// `CancellationError` instead of executing destructive work after a prior operation finishes (R48 F-02).
    private func acquireCancellable(_ incident: UUID) async throws {
        try Task.checkCancellation()
        if !busyIncidents.contains(incident) {
            busyIncidents.insert(incident)
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if !self.busyIncidents.contains(incident) {
                    self.busyIncidents.insert(incident)
                    cont.resume(returning: ())
                    return
                }
                self.activeQueues[incident, default: []].append(AcquireWaiter(
                    id: waiterID,
                    resumeSuccess: { cont.resume(returning: ()) },
                    resumeFailure: { cont.resume(throwing: $0) }
                ))
                self.onAcquireWaiterQueuedForTesting?(incident)
            }
        } onCancel: {
            Task {
                await self.cancelQueuedWaiter(incident: incident, waiterID: waiterID, error: CancellationError())
            }
        }
        if Task.isCancelled {
            release(incident)
            throw CancellationError()
        }
    }

    private func cancelQueuedWaiter(incident: UUID, waiterID: UUID, error: Error) {
        guard var waiters = activeQueues[incident],
              let idx = waiters.firstIndex(where: { $0.id == waiterID }) else { return }
        let removed = waiters.remove(at: idx)
        activeQueues[incident] = waiters.isEmpty ? nil : waiters
        removed.resumeFailure(error)
    }

    private func acquire(_ incident: UUID, deadline: Date) async throws {
        try Task.checkCancellation()
        if Date() >= deadline {
            throw FeedbackAttachmentError.timedOut
        }
        if !busyIncidents.contains(incident) {
            busyIncidents.insert(incident)
            return
        }
        let waiterID = UUID()
        let remaining = max(0.01, deadline.timeIntervalSinceNow)
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            await self.cancelQueuedWaiter(incident: incident, waiterID: waiterID, error: FeedbackAttachmentError.timedOut)
        }
        defer { timeoutTask.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                if Date() >= deadline {
                    cont.resume(throwing: FeedbackAttachmentError.timedOut)
                    return
                }
                if !self.busyIncidents.contains(incident) {
                    self.busyIncidents.insert(incident)
                    cont.resume(returning: ())
                    return
                }
                self.activeQueues[incident, default: []].append(AcquireWaiter(
                    id: waiterID,
                    resumeSuccess: { cont.resume(returning: ()) },
                    resumeFailure: { cont.resume(throwing: $0) }
                ))
                self.onAcquireWaiterQueuedForTesting?(incident)
            }
        } onCancel: {
            Task {
                await self.cancelQueuedWaiter(incident: incident, waiterID: waiterID, error: CancellationError())
            }
        }
        if Task.isCancelled {
            release(incident)
            throw CancellationError()
        }
    }

    private func release(_ incident: UUID) {
        if var waiters = activeQueues[incident], !waiters.isEmpty {
            let next = waiters.removeFirst()
            activeQueues[incident] = waiters.isEmpty ? nil : waiters
            next.resumeSuccess()
        } else {
            busyIncidents.remove(incident)
        }
    }

    /// Concurrent worker queue so a journal lock wait on one incident does not starve unrelated
    /// incidents; same-incident serialization is enforced by the per-incident actor queue (Q16-07).
    private static let prepareIOQueue = DispatchQueue(
        label: "com.xykong.Markdown.FeedbackAttachmentCoordinatorIO",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Serializes local `.staged` publication on the exact same per-incident actor queue as `revoke`
    /// under ONE shared deadline across queue admission and journal lock acquisition, checking
    /// cancellation and `expectedRevocationGeneration` before publishing (H6-07, Q16-07).
    func prepare(
        _ draft: IncidentDraft,
        zip: URL,
        expectedZipSHA256: String,
        expectedRevocationGeneration: UInt64,
        timeout: TimeInterval = 20.0,
        onWorkerThread: ((Bool) -> Void)? = nil
    ) async throws -> FeedbackAttachmentJob {
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        try await acquire(draft.incident.id, deadline: deadline)
        defer { release(draft.incident.id) }

        try Task.checkCancellation()
        if Date() >= deadline {
            throw FeedbackAttachmentError.timedOut
        }
        guard Self.currentRevocationGeneration(for: draft.incident.id) == expectedRevocationGeneration else {
            throw FeedbackAttachmentError.busy
        }
        let incidentID = draft.incident.id
        let cancelFlag = PrepareCancelFlag()
        // R40 F-14: Share one atomic commit decision between timer/task cancellation and worker
        // publication across ALL write paths (new directory, existing-job metadata update, repair).
        final class PrepareCommitGate: @unchecked Sendable {
            private enum State { case open, cancelled, timedOut, committing }
            private let lock = NSLock()
            private var state: State = .open
            func tryCancel(timedOut: Bool) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard state == .open else { return false }
                state = timedOut ? .timedOut : .cancelled
                return true
            }
            func tryBeginCommit(deadline: Date, revocationMatches: () -> Bool) -> Result<Void, Error> {
                lock.lock()
                defer { lock.unlock() }
                switch state {
                case .timedOut:
                    return .failure(FeedbackAttachmentError.timedOut)
                case .cancelled:
                    return .failure(CancellationError())
                case .committing:
                    return .success(())
                case .open:
                    if Date() >= deadline {
                        state = .timedOut
                        return .failure(FeedbackAttachmentError.timedOut)
                    }
                    if !revocationMatches() {
                        state = .cancelled
                        return .failure(FeedbackAttachmentError.busy)
                    }
                    state = .committing
                    return .success(())
                }
            }
        }
        let commitGate = PrepareCommitGate()
        // R45 F-02: Share one synchronized settlement object across cancellation, timeout, and
        // worker completion so pre-commit task cancellation resumes the continuation immediately
        // (releasing the per-incident actor queue for `revoke`) even if the worker is blocked in I/O,
        // and cancellation arriving before continuation registration settles cleanly once.
        final class PrepareSettlement: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<FeedbackAttachmentJob, Error>?
            private var pendingResult: Result<FeedbackAttachmentJob, Error>?
            private var settled = false
            private var timer: DispatchSourceTimer?

            func attachTimer(_ t: DispatchSourceTimer) {
                lock.lock()
                if settled {
                    lock.unlock()
                    t.cancel()
                    return
                }
                timer = t
                lock.unlock()
            }

            func attachContinuation(_ cont: CheckedContinuation<FeedbackAttachmentJob, Error>) {
                lock.lock()
                if let pending = pendingResult {
                    pendingResult = nil
                    settled = true
                    let t = timer
                    timer = nil
                    lock.unlock()
                    t?.cancel()
                    cont.resume(with: pending)
                    return
                }
                continuation = cont
                lock.unlock()
            }

            func resumeOnce(_ result: Result<FeedbackAttachmentJob, Error>) {
                lock.lock()
                guard !settled else {
                    lock.unlock()
                    return
                }
                settled = true
                let cont = continuation
                continuation = nil
                let t = timer
                timer = nil
                if cont == nil {
                    pendingResult = result
                }
                lock.unlock()
                t?.cancel()
                cont?.resume(with: result)
            }
        }
        let settlement = PrepareSettlement()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                settlement.attachContinuation(continuation)
                if Task.isCancelled {
                    if commitGate.tryCancel(timedOut: false) {
                        cancelFlag.cancel()
                        settlement.resumeOnce(.failure(CancellationError()))
                    }
                    return
                }
                let remaining = max(0.01, deadline.timeIntervalSinceNow)
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                timer.schedule(deadline: .now() + remaining)
                timer.setEventHandler {
                    if commitGate.tryCancel(timedOut: true) {
                        cancelFlag.cancel()
                        settlement.resumeOnce(.failure(FeedbackAttachmentError.timedOut))
                    }
                }
                settlement.attachTimer(timer)
                timer.resume()

                Self.prepareIOQueue.async {
                    onWorkerThread?(Thread.isMainThread)
                    if cancelFlag.isCancelled {
                        settlement.resumeOnce(.failure(Date() >= deadline ? FeedbackAttachmentError.timedOut : CancellationError()))
                        return
                    }
                    do {
                        let job = try FeedbackAttachmentJob.prepare(
                            draft,
                            zip: zip,
                            expectedZipSHA256: expectedZipSHA256,
                            deadline: deadline,
                            shouldCancel: { cancelFlag.isCancelled },
                            shouldAbortBeforeCommit: {
                                cancelFlag.isCancelled
                                    || Date() >= deadline
                                    || Self.currentRevocationGeneration(for: incidentID) != expectedRevocationGeneration
                            },
                            tryBeginCommit: {
                                commitGate.tryBeginCommit(deadline: deadline) {
                                    Self.currentRevocationGeneration(for: incidentID) == expectedRevocationGeneration
                                }
                            }
                        )
                        settlement.resumeOnce(.success(job))
                    } catch {
                        settlement.resumeOnce(.failure(error))
                    }
                }
            }
        } onCancel: {
            if commitGate.tryCancel(timedOut: false) {
                cancelFlag.cancel()
                settlement.resumeOnce(.failure(CancellationError()))
            }
        }
    }

    /// Discards ONLY a confirmed-corrupt local folder while refusing to delete any valid readable job
    /// OR any temporarily unreadable (permission/I/O error) folder that still holds the only remote
    /// deletion capability (H6-06, H10-01).
    func discardCorruptLocalJob(incident: UUID) async throws -> FeedbackAttachmentRevokeOutcome {
        try Task.checkCancellation()
        advanceRevocationGeneration(for: incident)
        try await acquireCancellable(incident)
        defer { release(incident) }
        try Task.checkCancellation()

        enum DiscardInspectOutcome {
            case removed
            case absent
            case recoveredValid
        }
        let outcome: DiscardInspectOutcome = try FeedbackAttachmentJournalLock.withLock(root: FeedbackAttachmentJob.root) {
            let folder = FeedbackAttachmentJob.root.appendingPathComponent(incident.uuidString, isDirectory: true)
            switch FeedbackAttachmentJob.inspectMetadata(incident) {
            case .absent:
                return .absent
            case .loaded:
                // A valid readable job exists; refuse unkeyed deletion and report recovery distinctly (H16-20)!
                return .recoveredValid
            case .transientIOError:
                // Never destroy the only local deletion record on a transient I/O or permission error (H10-01)!
                throw FeedbackAttachmentError.transientReadError
            case .corruptJournal:
                guard FileManager.default.fileExists(atPath: folder.path) else { return .absent }
                try FileManager.default.removeItem(at: folder)
                return .removed
            }
        }
        switch outcome {
        case .removed:
            FeedbackAttachmentJob.postJobsDidChange(incidentID: incident)
            advanceRevocationGeneration(for: incident)
            return .localDiscarded
        case .recoveredValid:
            return .recoveredValid
        case .absent:
            return .notFound
        }
    }

    func upload(
        incident: UUID,
        expectedKey: String,
        expectedSHA256: String,
        sharePublic: Bool,
        client: FeedbackAttachmentClient,
        allowReplacementUpload: Bool = false,
        now: @escaping () -> Date = Date.init
    ) async throws -> FeedbackAttachmentReceipt {
        try await acquireCancellable(incident)
        defer { release(incident) }

        try Task.checkCancellation()
        // Read capability metadata ONLY (decoupled from document.txt so corrupt document text never breaks upload/receipt persistence).
        let job = try FeedbackAttachmentJob.loadMetadata(incident)
        guard job.key == expectedKey,
              (job.sharePublic ?? false) == sharePublic,
              job.effectiveUploadState != .revoked,
              job.uncertainDeletionRequestedAt == nil else {
            throw FeedbackAttachmentError.busy
        }
        // Q30-14: A confirmed server receipt-ID conflict remains durably blocked until explicit
        // deletion reconciles the live server object so retries never appear resolved while `.uncertain`.
        if job.receiptIDConflictDetected == true {
            throw FeedbackAttachmentError.existingReceiptMismatch
        }
        let bytes = try job.readVerifiedZIP()
        guard FeedbackAttachmentClient.digest(bytes) == expectedSHA256 else {
            throw FeedbackAttachmentError.tampered
        }

        // Separate read-only receipt verification from explicit replacement re-upload (Q22-44),
        // and distinguish confirmed HTTP 404 absence from a live HTTP 200 receipt carrying a
        // different object ID so a live server object is NEVER downgraded to local-only `.staged` (Q29-02).
        if let existingReceipt = job.receipt {
            if !allowReplacementUpload {
                let verification = try await client.verifyExistingDetailed(
                    bytes,
                    key: job.key,
                    expectedReceiptID: existingReceipt.id,
                    sharePublic: sharePublic
                )
                switch verification {
                case .matched(let verified):
                    return verified
                case .notFound:
                    // Server confirmed 404 absence: clear stale receipt/association state and mark `.staged`
                    // so explicit retry creates a fresh upload or Delete can safely discard locally (Q22-44).
                    _ = try? FeedbackAttachmentJob.updateMetadataCAS(
                        incident: incident,
                        expectedKey: expectedKey,
                        expectedRevision: job.effectiveRevision
                    ) { current in
                        guard current.uncertainDeletionRequestedAt == nil,
                              current.effectiveUploadState != .revoked else {
                            return false
                        }
                        current.receipt = nil
                        current.linked = false
                        current.linkedIssueNumber = nil
                        current.opened = false
                        current.uploadState = .staged
                        current.stagedRetryAt = now()
                        current.receiptIDConflictDetected = nil
                        return true
                    }
                    throw FeedbackAttachmentError.existingReceiptMissing
                case .mismatched(let serverReceipt):
                    // Q29-02, Q30-14 & R40 F-02: Server returned HTTP 200 with a valid schema-2
                    // receipt for this key carrying a different object ID. Durably record the
                    // replacement receipt + `.uncertain` + conflict flag, retrying across benign
                    // revision advances (e.g. `markOpened`), and NEVER silently drop the conflict!
                    var recordedConflict = false
                    for _ in 0..<5 {
                        guard let latest = try FeedbackAttachmentJob.loadMetadataIfPresent(incident),
                              latest.key == expectedKey,
                              latest.effectiveUploadState != .revoked,
                              latest.uncertainDeletionRequestedAt == nil else {
                            throw FeedbackAttachmentError.busy
                        }
                        if latest.receipt?.id == serverReceipt.id
                            && latest.receiptIDConflictDetected == true
                            && latest.effectiveUploadState == .uncertain {
                            recordedConflict = true
                            break
                        }
                        if try FeedbackAttachmentJob.updateMetadataCAS(
                            incident: incident,
                            expectedKey: expectedKey,
                            expectedRevision: latest.effectiveRevision
                        ) { current in
                            guard current.uncertainDeletionRequestedAt == nil,
                                  current.effectiveUploadState != .revoked else {
                                return false
                            }
                            current.receipt = serverReceipt
                            current.linked = false
                            current.linkedIssueNumber = nil
                            current.associationPendingIssueNumber = nil
                            current.associationPendingReceiptID = nil
                            current.associationPendingAttemptID = nil
                            current.opened = false
                            current.uploadState = .uncertain
                            current.receiptIDConflictDetected = true
                            return true
                        } != nil {
                            recordedConflict = true
                            break
                        }
                    }
                    guard recordedConflict else {
                        throw FeedbackAttachmentError.persistenceFailed
                    }
                    throw FeedbackAttachmentError.existingReceiptMismatch
                }
            }
        }

        // Journal `.uploading` (clearing any stale receipt/association/opened flags before a fresh POST)
        // so an unconfirmed replacement POST reconciles via X-Upload-Key instead of deleting an old ID (Q22-44).
        // Verify post-upload receipt metadata headroom BEFORE sending the network upload so even a
        // previously staged job with oversized notes fails cleanly before POSTing (Q27-08).
        var budgetExceededBeforeUpload = false
        let marked = try FeedbackAttachmentJob.updateMetadataCAS(
            incident: incident,
            expectedKey: expectedKey,
            expectedRevision: job.effectiveRevision
        ) { current in
            // Reject upload under the journal lock while deletion confirmation is pending (S2-02, H04).
            guard current.uncertainDeletionRequestedAt == nil,
                  current.effectiveUploadState != .revoked else {
                return false
            }
            if current.receipt != nil {
                current.receipt = nil
                current.linked = false
                current.linkedIssueNumber = nil
                current.opened = false
            }
            current.uploadState = .uploading
            current.lastAttemptAt = now()
            do {
                try current.validatePostUploadMetadataBudget()
            } catch {
                budgetExceededBeforeUpload = true
                return false
            }
            return true
        }
        if budgetExceededBeforeUpload {
            throw FeedbackAttachmentError.tooLarge
        }
        guard let marked, marked.effectiveUploadState == .uploading, marked.uncertainDeletionRequestedAt == nil else {
            throw FeedbackAttachmentError.busy
        }

        let activeUploadToken = "\(incident.uuidString):\(expectedKey)"
        Self.markUploadActive(activeUploadToken, active: true)
        defer { Self.markUploadActive(activeUploadToken, active: false) }

        var heldSendLease: FeedbackAttachmentJob.SendLease? = nil
        defer { heldSendLease?.release() }
        let beforeLeaseHook = afterLookupBeforeSendLeaseHookForTesting
        let afterLeaseHook = afterSendLeaseBeforePostHookForTesting
        let journalRoot = FeedbackAttachmentJob.root

        do {
            let receipt = try await client.upload(
                bytes,
                incident: job.incident.id,
                key: job.key,
                sharePublic: sharePublic,
                beforePost: {
                    // QS-02: Revalidate the job & deletion flag AFTER the 404 lookup and hold a
                    // cross-process per-job send lease across POST + receipt persistence, updating
                    // `lastAttemptAt` right at dispatch so the commit grace window measures from the
                    // actual send and `revoke` cannot discard while a sender can still commit.
                    if let beforeLeaseHook {
                        await beforeLeaseHook()
                    }
                    try Task.checkCancellation()
                    guard let lease = FeedbackAttachmentJob.SendLease.acquire(
                        root: journalRoot,
                        incident: incident,
                        nonBlocking: false
                    ) else {
                        throw FeedbackAttachmentError.busy
                    }
                    heldSendLease = lease
                    var revalidatedOK = false
                    let revalidated = try FeedbackAttachmentJob.updateMetadataCAS(
                        incident: incident,
                        expectedKey: expectedKey,
                        migrateLegacyDocument: false
                    ) { current in
                        guard current.uncertainDeletionRequestedAt == nil,
                              current.effectiveUploadState != .revoked,
                              current.receipt == nil else {
                            return false
                        }
                        current.uploadState = .uploading
                        current.lastAttemptAt = now()
                        revalidatedOK = true
                        return true
                    }
                    guard revalidatedOK,
                          let revalidated,
                          revalidated.effectiveUploadState == .uploading,
                          revalidated.uncertainDeletionRequestedAt == nil,
                          revalidated.receipt == nil else {
                        lease.release()
                        heldSendLease = nil
                        throw FeedbackAttachmentError.busy
                    }
                    if let afterLeaseHook {
                        await afterLeaseHook()
                    }
                }
            )
            // Durably persist the confirmed receipt via metadata-only CAS (never depends on document.txt).
            // Reset stale `linked` / `linkedIssueNumber` / `opened` whenever a replacement receipt ID is
            // stored so `associate` never skips linking the new object (Q22-44).
            // Preserve a concurrent cross-instance deletion request (`uncertainDeletionRequestedAt`) while
            // recording the receipt so Delete can now revoke the server object and Continue stays gated (Q9-04).
            var preservedPendingDeletion = false
            let saved = try FeedbackAttachmentJob.updateMetadataCAS(
                incident: incident,
                expectedKey: expectedKey
            ) { current in
                let replacedObject = (current.receipt?.id != receipt.id)
                current.receipt = receipt
                if replacedObject {
                    current.linked = false
                    current.linkedIssueNumber = nil
                    current.opened = false
                }
                if current.uncertainDeletionRequestedAt != nil {
                    current.uploadState = .uncertain
                    preservedPendingDeletion = true
                } else {
                    current.uploadState = .uploaded
                }
                return true
            }
            guard saved != nil else {
                // Job disappeared or changed unexpectedly; surface persistence failure rather than claiming receipt is saved.
                throw FeedbackAttachmentError.persistenceFailed
            }
            if preservedPendingDeletion {
                throw FeedbackAttachmentError.busy
            }
            return receipt
        } catch {
            // Preserve the capability key durably under `.uncertain` so retry/revoke always reconciles with the server.
            _ = try? FeedbackAttachmentJob.updateMetadataCAS(
                incident: incident,
                expectedKey: expectedKey
            ) { current in
                guard current.receipt == nil else { return false }
                current.uploadState = .uncertain
                current.lastAttemptAt = now()
                return true
            }
            throw error
        }
    }

    @discardableResult
    func revoke(
        incident: UUID,
        expectedKey: String? = nil,
        client: FeedbackAttachmentClient,
        now: () -> Date = Date.init
    ) async throws -> FeedbackAttachmentRevokeOutcome {
        try Task.checkCancellation()
        // Advance revocation generation immediately when Delete begins so any concurrent
        // background resource verification in an open review window aborts before staging (H03).
        advanceRevocationGeneration(for: incident)
        try await acquireCancellable(incident)
        defer { release(incident) }

        for _ in 0..<4 {
            try Task.checkCancellation()
            // Read capability metadata ONLY so corrupt/unreadable document.txt NEVER blocks deletion!
            guard let job = try FeedbackAttachmentJob.loadMetadataIfPresent(incident) else {
                advanceRevocationGeneration(for: incident)
                return .notFound
            }
            if let expectedKey, job.key != expectedKey {
                return .keyMismatch
            }
            let key = job.key
            let observedRevision = job.effectiveRevision
            let observedAttemptAt = job.lastAttemptAt
            let observedDeletionRequestedAt = job.uncertainDeletionRequestedAt

            if job.effectiveUploadState == .staged && job.receipt == nil {
                if let hook = beforeStagedRemoveHook {
                    await hook()
                }
                try Task.checkCancellation()
                if try FeedbackAttachmentJob.removeStagedFolderIfMatching(
                    incident: incident,
                    expectedKey: key,
                    expectedRevision: observedRevision
                ) {
                    advanceRevocationGeneration(for: incident)
                    ErrorFeedback.invalidateAttachmentReceipt(for: incident, deletedKey: key)
                    return .localDiscarded
                }
                // Another process claimed or modified this job between read and removal; reload and reconcile (S2-01).
                continue
            }

            let receipt: FeedbackAttachmentReceipt?
            let receiptCameFromJournal: Bool
            if let saved = job.receipt {
                receipt = saved
                receiptCameFromJournal = true
            } else if let bytes = try? job.readVerifiedZIP() {
                try Task.checkCancellation()
                receipt = try await client.lookup(bytes, key: key)
                receiptCameFromJournal = false
            } else if let size = job.zipSize, let sha = job.zipSHA256 {
                try Task.checkCancellation()
                receipt = try await client.lookup(size: size, sha256: sha, key: key)
                receiptCameFromJournal = false
            } else {
                throw FeedbackAttachmentError.tampered
            }

            if let receipt {
                try Task.checkCancellation()
                let deleteStatus = try await client.deleteDetailed(receipt)
                // R40 F-02: When DELETE returns 404 (the locally cached receipt ID was already gone),
                // recheck the upload key on the server before marking the job revoked and deleting
                // the journal so a live replacement object (R2) is never stranded without its local record!
                if deleteStatus == 404 {
                    let lookupSize = job.zipSize ?? receipt.size
                    let lookupSHA = job.zipSHA256 ?? receipt.sha256
                    if let liveServerReceipt = try await client.lookup(size: lookupSize, sha256: lookupSHA, key: key) {
                        guard liveServerReceipt.id != receipt.id else {
                            throw FeedbackAttachmentError.busy
                        }
                        var recordedReplacement = false
                        for _ in 0..<5 {
                            guard let latest = try FeedbackAttachmentJob.loadMetadataIfPresent(incident),
                                  latest.key == key,
                                  latest.effectiveUploadState != .revoked else {
                                return .keyMismatch
                            }
                            if latest.receipt?.id == liveServerReceipt.id
                                && latest.receiptIDConflictDetected == true
                                && latest.effectiveUploadState == .uncertain {
                                recordedReplacement = true
                                break
                            }
                            if try FeedbackAttachmentJob.updateMetadataCAS(
                                incident: incident,
                                expectedKey: key,
                                expectedRevision: latest.effectiveRevision,
                                migrateLegacyDocument: false
                            ) { current in
                                guard current.effectiveUploadState != .revoked else { return false }
                                current.receipt = liveServerReceipt
                                current.linked = false
                                current.linkedIssueNumber = nil
                                current.associationPendingIssueNumber = nil
                                current.associationPendingReceiptID = nil
                                current.associationPendingAttemptID = nil
                                current.opened = false
                                current.uploadState = .uncertain
                                current.receiptIDConflictDetected = true
                                return true
                            } != nil {
                                recordedReplacement = true
                                break
                            }
                        }
                        guard recordedReplacement else {
                            throw FeedbackAttachmentError.persistenceFailed
                        }
                        return .keyMismatch
                    }
                }
                // QS-01: Bind the revoke commit strictly to BOTH the observed revision and the
                // deleted receipt ID so a concurrent replacement upload (R2) saved under the same
                // key while DELETE(R1) was in flight is NEVER marked revoked or deleted from disk!
                var didMarkRevoked = false
                let markedRevoked = try FeedbackAttachmentJob.updateMetadataCAS(
                    incident: incident,
                    expectedKey: key,
                    expectedRevision: observedRevision,
                    allowRevoked: true,
                    migrateLegacyDocument: false
                ) { current in
                    if receiptCameFromJournal {
                        guard current.receipt?.id == receipt.id else { return false }
                    } else {
                        guard current.receipt == nil || current.receipt?.id == receipt.id else { return false }
                    }
                    current.uploadState = .revoked
                    didMarkRevoked = true
                    return true
                }
                guard didMarkRevoked,
                      let markedRevoked,
                      markedRevoked.effectiveUploadState == .revoked else {
                    // QS-09: Use throwing metadata read so transient local I/O errors are never
                    // mistaken for confirmed absence; accept absence only on an explicit nil read.
                    guard let live = try FeedbackAttachmentJob.loadMetadataIfPresent(incident) else {
                        advanceRevocationGeneration(for: incident)
                        ErrorFeedback.invalidateAttachmentReceipt(for: incident, deletedKey: key)
                        return .serverRevoked
                    }
                    if live.key != key || (live.receipt != nil && live.receipt?.id != receipt.id) {
                        // A replacement object was recorded concurrently; keep the journal intact
                        // and require explicit review before deleting the replacement (QS-01).
                        return .keyMismatch
                    }
                    continue
                }
                let removedRevoked = try FeedbackAttachmentJob.removeRevokedFolderIfMatching(
                    incident: incident,
                    expectedKey: key,
                    expectedRevision: markedRevoked.effectiveRevision
                )
                if !removedRevoked {
                    if try FeedbackAttachmentJob.loadMetadataIfPresent(incident) != nil {
                        continue
                    }
                }
                advanceRevocationGeneration(for: incident)
                ErrorFeedback.invalidateAttachmentReceipt(for: incident, deletedKey: key)
                return .serverRevoked
            }

            // Lookup returned 404 for an `.uncertain` / `.uploading` job.
            // Do NOT finalize deletion on a single miss while a previously transmitted POST may still commit,
            // OR while ANY process currently holds the per-job send lease (QS-02)!
            try Task.checkCancellation()
            let currentNow = now()
            let referenceTime = observedAttemptAt ?? job.created
            let withinCommitWindow = currentNow.timeIntervalSince(referenceTime) < FeedbackAttachmentJob.uncertainCommitGraceSeconds
            let firstLookupMiss = (observedDeletionRequestedAt == nil)
            let sendLeaseForRetirement: FeedbackAttachmentJob.SendLease? = (!firstLookupMiss && !withinCommitWindow)
                ? FeedbackAttachmentJob.SendLease.acquire(root: FeedbackAttachmentJob.root, incident: incident, nonBlocking: true)
                : nil
            defer { sendLeaseForRetirement?.release() }
            let activeSenderLeaseHeld = (!firstLookupMiss && !withinCommitWindow && sendLeaseForRetirement == nil)

            if firstLookupMiss || withinCommitWindow || activeSenderLeaseHeld {
                let updated = try FeedbackAttachmentJob.updateMetadataCAS(
                    incident: incident,
                    expectedKey: key,
                    expectedRevision: observedRevision,
                    migrateLegacyDocument: false
                ) { current in
                    guard current.receipt == nil,
                          current.effectiveUploadState != .uploaded,
                          current.lastAttemptAt == observedAttemptAt else {
                        return false
                    }
                    current.uploadState = .uncertain
                    if current.uncertainDeletionRequestedAt == nil {
                        current.uncertainDeletionRequestedAt = currentNow
                    }
                    return true
                }
                guard let updated, updated.receipt == nil, updated.uncertainDeletionRequestedAt != nil else {
                    continue
                }
                return .pendingConfirmation
            }

            // Confirmed absent on server after the full resource-timeout grace window has elapsed
            // AND with the cross-process send lease held so no sender can race POST dispatch (S2-01, QS-02).
            let retired = try FeedbackAttachmentJob.updateMetadataCAS(
                incident: incident,
                expectedKey: key,
                expectedRevision: observedRevision,
                allowRevoked: true,
                migrateLegacyDocument: false
            ) { current in
                guard current.receipt == nil,
                      current.effectiveUploadState != .uploaded,
                      current.lastAttemptAt == observedAttemptAt,
                      current.uncertainDeletionRequestedAt == observedDeletionRequestedAt else {
                    return false
                }
                current.uploadState = .revoked
                return true
            }
            guard let retired, retired.effectiveUploadState == .revoked else {
                continue
            }
            let removedAbsent = try FeedbackAttachmentJob.removeRevokedFolderIfMatching(
                incident: incident,
                expectedKey: key,
                expectedRevision: retired.effectiveRevision
            )
            if !removedAbsent {
                // QS-09: Distinguish transient local read failure from genuine absence before
                // claiming the local draft was discarded.
                if try FeedbackAttachmentJob.loadMetadataIfPresent(incident) != nil {
                    continue
                }
            }
            advanceRevocationGeneration(for: incident)
            ErrorFeedback.invalidateAttachmentReceipt(for: incident, deletedKey: key)
            // Distinguish confirmed absence after grace window from an executed server DELETE (Q7-23).
            return .absentOnServerDiscarded
        }
        throw FeedbackAttachmentError.busy
    }

    func markOpened(incident: UUID, expectedKey: String? = nil) async {
        guard !Task.isCancelled else { return }
        do {
            try await acquireCancellable(incident)
        } catch {
            return
        }
        defer { release(incident) }

        for _ in 0..<3 {
            guard !Task.isCancelled else { return }
            guard let job = try? FeedbackAttachmentJob.loadMetadataIfPresent(incident) else { return }
            if let expectedKey, job.key != expectedKey { return }
            guard !job.opened else { return }
            if (try? FeedbackAttachmentJob.updateMetadataCAS(
                incident: incident,
                expectedKey: job.key,
                expectedRevision: job.effectiveRevision,
                mutate: { current in
                    current.opened = true
                    return true
                }
            )) != nil {
                return
            }
        }
    }

    /// Test helper draining `prepareIOQueue` after a timed-out prepare releases its hook (R41 F-23).
    func drainPrepareIOQueueForTesting() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            Self.prepareIOQueue.async {
                cont.resume()
            }
        }
    }

    func associate(incident: UUID, issue: Int, client: FeedbackAttachmentClient = FeedbackAttachmentClient()) async {
        guard issue > 0, !Task.isCancelled else { return }
        do {
            try await acquireCancellable(incident)
        } catch {
            return
        }
        defer { release(incident) }
        guard !Task.isCancelled else { return }

        guard let initialJob = try? FeedbackAttachmentJob.loadMetadataIfPresent(incident),
              initialJob.effectiveUploadState == .uploaded,
              let initialReceipt = initialJob.receipt else { return }
        // R40 F-07: Skip ONLY a settled match (`associationPendingIssueNumber == nil`); if a prior
        // switch to another issue lost its reply, switching back to `linkedIssueNumber` MUST still
        // POST and settle the target on the server!
        if initialJob.linked && initialJob.linkedIssueNumber == issue && initialJob.associationPendingIssueNumber == nil {
            return
        }

        // R40 F-07 & R41 F-03: Serialize association per receipt across running app instances without
        // blocking Swift's cooperative thread pool. NEVER send an unlocked request if lease
        // acquisition fails — leave the association retryable for the next sync.
        guard let lease: FeedbackAttachmentJob.AssociationLease = await withCheckedContinuation({ cont in
            Self.prepareIOQueue.async {
                cont.resume(returning: FeedbackAttachmentJob.AssociationLease.acquire(
                    root: FeedbackAttachmentJob.root,
                    receiptID: initialReceipt.id
                ))
            }
        }) else {
            return
        }
        defer { lease.release() }
        guard !Task.isCancelled else { return }

        guard let job = try? FeedbackAttachmentJob.loadMetadataIfPresent(incident),
              job.effectiveUploadState == .uploaded,
              let receipt = job.receipt,
              receipt.id == initialReceipt.id else { return }
        if job.linked && job.linkedIssueNumber == issue && job.associationPendingIssueNumber == nil {
            return
        }
        let expectedKey = job.key
        let attemptID = UUID().uuidString

        // F-02 & R40 F-07: Durably record pending association intent AND a per-attempt token BEFORE
        // issuing the server POST so a dropped response never allows expiry pruning to discard the
        // deletion credential AND a late response from another attempt can never overwrite a newer target.
        var markedPending = false
        for _ in 0..<5 {
            guard let latest = try? FeedbackAttachmentJob.loadMetadataIfPresent(incident),
                  latest.key == expectedKey,
                  latest.effectiveUploadState == .uploaded,
                  latest.receipt?.id == receipt.id else { return }
            if latest.linked && latest.linkedIssueNumber == issue && latest.associationPendingIssueNumber == nil {
                return
            }
            if (try? FeedbackAttachmentJob.updateMetadataCAS(
                incident: incident,
                expectedKey: expectedKey,
                expectedRevision: latest.effectiveRevision,
                mutate: { current in
                    guard current.effectiveUploadState == .uploaded,
                          current.receipt?.id == receipt.id else { return false }
                    current.associationPendingIssueNumber = issue
                    current.associationPendingReceiptID = receipt.id
                    current.associationPendingAttemptID = attemptID
                    return true
                }
            )) != nil {
                markedPending = true
                break
            }
        }
        guard markedPending else { return }

        do {
            try await client.associate(receipt, issue: issue)
            for _ in 0..<5 {
                guard let latest = try? FeedbackAttachmentJob.loadMetadataIfPresent(incident),
                      latest.key == expectedKey,
                      latest.effectiveUploadState == .uploaded,
                      latest.receipt?.id == receipt.id else { return }
                // R40 F-07: Bind completion strictly to this pending attempt so a late response
                // can never overwrite a newer association target!
                guard latest.associationPendingIssueNumber == issue,
                      latest.associationPendingReceiptID == receipt.id,
                      latest.associationPendingAttemptID == attemptID else {
                    return
                }
                if (try? FeedbackAttachmentJob.updateMetadataCAS(
                    incident: incident,
                    expectedKey: expectedKey,
                    expectedRevision: latest.effectiveRevision,
                    mutate: { current in
                        guard current.effectiveUploadState == .uploaded,
                              current.receipt?.id == receipt.id,
                              current.associationPendingIssueNumber == issue,
                              current.associationPendingReceiptID == receipt.id,
                              current.associationPendingAttemptID == attemptID else { return false }
                        current.linked = true
                        current.linkedIssueNumber = issue
                        current.associationPendingIssueNumber = nil
                        current.associationPendingReceiptID = nil
                        current.associationPendingAttemptID = nil
                        return true
                    }
                )) != nil {
                    return
                }
            }
        } catch {
            // Keep pending association protection & capability; next synchronization retries cleanly.
        }
    }
}
