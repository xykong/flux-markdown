import CryptoKit
import Foundation

struct FeedbackAttachmentReceipt: Codable, Equatable {
    let id: String
    let url: URL?
    let size: Int
    let sha256: String
    let delete_token: String
    let expires_at: Int
    let visibility: String
    let schema_version: Int?

    var reference: String { "FM-" + id }

    enum CodingKeys: String, CodingKey {
        case id, url, size, sha256, delete_token, expires_at, visibility, schema_version
    }

    init(
        id: String,
        url: URL?,
        size: Int,
        sha256: String,
        delete_token: String,
        expires_at: Int,
        visibility: String = "public",
        schema_version: Int? = 2
    ) {
        self.id = id
        self.url = url
        self.size = size
        self.sha256 = sha256
        self.delete_token = delete_token
        self.expires_at = expires_at
        self.visibility = visibility
        self.schema_version = schema_version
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
    }

    func valid(size: Int, sha: String) -> Bool {
        guard Self.hex(id), Self.hex(delete_token), Self.hex(sha256), self.size == size, sha256 == sha else {
            return false
        }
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
    case invalid
    case http(Int)
    case tooLarge
    case busy
    case tampered
    case corrupt
}

enum FeedbackAttachmentRevokeOutcome: Equatable {
    case serverRevoked
    case localOnlyCleaned
    case nothingToRevoke
}

/// Fixed HTTPS origin, no cookies, credentials or redirects. Public downloads are SHA-256 verified
/// before publishing a link; private receipts are verified by the service without downloading.
private final class FeedbackNoRedirect: NSObject, URLSessionTaskDelegate {
    static let shared = FeedbackNoRedirect()
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class CancellableTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func store(_ task: URLSessionDataTask) {
        lock.lock()
        let shouldCancel = cancelled
        self.task = task
        lock.unlock()
        if shouldCancel {
            task.cancel()
        } else {
            task.resume()
        }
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
    private var session: URLSession!

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 90
        configuration.timeoutIntervalForResource = 180
        session = URLSession(configuration: configuration, delegate: FeedbackNoRedirect.shared, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func request(_ path: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://t.xykong.cc/feedback/" + path)!)
        r.httpMethod = method
        r.httpBody = body
        r.setValue("FluxMarkdown-Feedback", forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { r.setValue(value, forHTTPHeaderField: key) }
        return r
    }

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        try Task.checkCancellation()
        let box = CancellableTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let response = response as? HTTPURLResponse,
                          response.url == request.url,
                          let data,
                          data.count <= 25 * 1024 * 1024 else {
                        continuation.resume(throwing: FeedbackAttachmentError.invalid)
                        return
                    }
                    continuation.resume(returning: (data, response.statusCode))
                }
                box.store(task)
            }
        } onCancel: {
            box.cancel()
        }
    }

    func upload(_ bytes: Data, incident: UUID, key: String, sharePublic: Bool = false) async throws -> FeedbackAttachmentReceipt {
        guard !bytes.isEmpty, bytes.count <= 25 * 1024 * 1024, FeedbackAttachmentReceipt.hex(key) else {
            throw FeedbackAttachmentError.tooLarge
        }
        let sha = Self.digest(bytes)
        let (statusData, status) = try await send(request("uploads", headers: ["X-Upload-Key": key]))
        let data: Data
        if status == 200 {
            data = statusData
        } else if status == 404 {
            try Task.checkCancellation()
            let (posted, code) = try await send(request(
                "uploads",
                method: "POST",
                headers: [
                    "Content-Type": "application/zip",
                    "X-Incident-ID": incident.uuidString,
                    "X-Upload-Key": key,
                    "X-Content-SHA256": sha,
                    "X-Attachment-Visibility": sharePublic ? "public" : "private"
                ],
                body: bytes
            ))
            guard code == 200 else { throw FeedbackAttachmentError.http(code) }
            data = posted
        } else {
            throw FeedbackAttachmentError.http(status)
        }
        let receipt = try JSONDecoder().decode(FeedbackAttachmentReceipt.self, from: data)
        guard receipt.schema_version == 2,
              receipt.visibility == (sharePublic ? "public" : "private"),
              receipt.valid(size: bytes.count, sha: sha) else {
            throw FeedbackAttachmentError.invalid
        }
        guard sharePublic, let url = receipt.url else { return receipt }
        try Task.checkCancellation()
        let (download, code) = try await send(request("files/\(url.lastPathComponent)"))
        guard code == 200, download.count == bytes.count, Self.digest(download) == sha else {
            throw FeedbackAttachmentError.invalid
        }
        return receipt
    }

    func lookup(size: Int, sha256: String, key: String) async throws -> FeedbackAttachmentReceipt? {
        let (data, code) = try await send(request("uploads", headers: ["X-Upload-Key": key]))
        if code == 404 { return nil }
        guard code == 200 else { throw FeedbackAttachmentError.http(code) }
        let receipt = try JSONDecoder().decode(FeedbackAttachmentReceipt.self, from: data)
        guard receipt.valid(size: size, sha: sha256) else { throw FeedbackAttachmentError.invalid }
        return receipt
    }

    func lookup(_ bytes: Data, key: String) async throws -> FeedbackAttachmentReceipt? {
        try await lookup(size: bytes.count, sha256: Self.digest(bytes), key: key)
    }

    func delete(_ receipt: FeedbackAttachmentReceipt) async throws {
        guard receipt.valid(size: receipt.size, sha: receipt.sha256) else { throw FeedbackAttachmentError.invalid }
        let (_, code) = try await send(request(
            "objects/\(receipt.id)",
            method: "DELETE",
            headers: ["X-Delete-Token": receipt.delete_token]
        ))
        guard code == 204 || code == 404 else { throw FeedbackAttachmentError.http(code) }
    }

    func associate(_ receipt: FeedbackAttachmentReceipt, issue: Int) async throws {
        guard receipt.valid(size: receipt.size, sha: receipt.sha256) else { throw FeedbackAttachmentError.invalid }
        let data = try JSONSerialization.data(withJSONObject: ["issue": issue])
        let (_, code) = try await send(request(
            "objects/\(receipt.id)/issue",
            method: "POST",
            headers: ["X-Delete-Token": receipt.delete_token, "Content-Type": "application/json"],
            body: data
        ))
        guard code == 204 else { throw FeedbackAttachmentError.http(code) }
    }
}

/// Private local attachment journal: upload/delete capabilities stay in 0o600 files, never URLs or logs.
struct FeedbackAttachmentJob: Codable, Identifiable {
    enum UploadState: String, Codable {
        case staged
        case uploading
        case uploaded
        case uncertain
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
    var uploadState: UploadState = .staged
    var zipSize: Int?
    var zipSHA256: String?
    var externalDocument = false

    enum CodingKeys: String, CodingKey {
        case incident, notes, includeDiagnostics, document, displayName, fingerprint, key
        case receipt, sharePublic, opened, linked, created, uploadState, zipSize, zipSHA256, externalDocument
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
        uploadState: UploadState = .staged,
        zipSize: Int? = nil,
        zipSHA256: String? = nil,
        externalDocument: Bool = true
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
        self.uploadState = uploadState
        self.zipSize = zipSize
        self.zipSHA256 = zipSHA256
        self.externalDocument = externalDocument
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
        uploadState = try c.decodeIfPresent(UploadState.self, forKey: .uploadState) ?? (receipt != nil ? .uploaded : .staged)
        zipSize = try c.decodeIfPresent(Int.self, forKey: .zipSize)
        zipSHA256 = try c.decodeIfPresent(String.self, forKey: .zipSHA256)
        externalDocument = try c.decodeIfPresent(Bool.self, forKey: .externalDocument) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(incident, forKey: .incident)
        try c.encode(notes, forKey: .notes)
        try c.encode(includeDiagnostics, forKey: .includeDiagnostics)
        try c.encode(externalDocument ? "" : document, forKey: .document)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(fingerprint, forKey: .fingerprint)
        try c.encode(key, forKey: .key)
        try c.encodeIfPresent(receipt, forKey: .receipt)
        try c.encodeIfPresent(sharePublic, forKey: .sharePublic)
        try c.encode(opened, forKey: .opened)
        try c.encode(linked, forKey: .linked)
        try c.encode(created, forKey: .created)
        try c.encode(uploadState, forKey: .uploadState)
        try c.encodeIfPresent(zipSize, forKey: .zipSize)
        try c.encodeIfPresent(zipSHA256, forKey: .zipSHA256)
        try c.encode(externalDocument, forKey: .externalDocument)
    }

    static var directoryOverride: URL?
    private static let xctestFallbackRoot: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("FluxMarkdown-XCTest-FeedbackUploads-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    static var root: URL {
        if let directoryOverride { return directoryOverride }
        if FeedbackPanelStyle.isRunningUnderXCTest { return xctestFallbackRoot }
        return SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("FeedbackUploads", isDirectory: true)
    }
    var folder: URL { Self.root.appendingPathComponent(incident.id.uuidString, isDirectory: true) }
    var zip: URL { folder.appendingPathComponent("reproduction.zip") }
    var documentFile: URL { folder.appendingPathComponent("document.txt") }

    static func loadIfPresent(_ id: UUID) throws -> Self? {
        let url = root.appendingPathComponent(id.uuidString).appendingPathComponent("job.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try load(id)
    }

    static func load(_ id: UUID) throws -> Self {
        let url = root.appendingPathComponent(id.uuidString).appendingPathComponent("job.json")
        let data: Data
        do {
            data = try BoundedFileReader.read(url, maxBytes: 32 * 1024 * 1024, rejectSymlink: true)
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            throw FeedbackAttachmentError.tooLarge
        }
        var job: Self
        do {
            job = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw FeedbackAttachmentError.corrupt
        }
        guard job.incident.id == id, job.incident.isValid, FeedbackAttachmentReceipt.hex(job.key) else {
            throw FeedbackAttachmentError.invalid
        }
        if job.externalDocument {
            let docData = try BoundedFileReader.read(job.documentFile, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true)
            guard let text = String(data: docData, encoding: .utf8) else { throw FeedbackAttachmentError.corrupt }
            job.document = text
        }
        return job
    }

    func save(writeDocument: Bool = true) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Self.root.path)
        var persisted = self
        persisted.externalDocument = true
        if writeDocument || !FileManager.default.fileExists(atPath: documentFile.path) {
            try PrivateFileWriter.writeAtomic(Data(document.utf8), to: documentFile)
        }
        let url = folder.appendingPathComponent("job.json")
        try PrivateFileWriter.writeAtomic(try JSONEncoder().encode(persisted), to: url)
    }

    func readVerifiedZIP() throws -> Data {
        let data = try BoundedFileReader.read(zip, maxBytes: 25 * 1024 * 1024, rejectSymlink: true)
        if let expectedSize = zipSize, data.count != expectedSize {
            throw FeedbackAttachmentError.tampered
        }
        if let expectedSHA = zipSHA256, FeedbackAttachmentClient.digest(data) != expectedSHA {
            throw FeedbackAttachmentError.tampered
        }
        return data
    }

    static func prepare(_ draft: IncidentDraft, zip: URL) throws -> Self {
        let fingerprint = draft.attachmentFingerprint ?? FeedbackAttachmentClient.digest(
            Data((draft.materialContext?.document ?? "").utf8) + Data(draft.report.utf8)
        )
        let incomingBytes = try BoundedFileReader.read(zip, maxBytes: 25 * 1024 * 1024, rejectSymlink: true)
        let incomingSHA = FeedbackAttachmentClient.digest(incomingBytes)

        if var previous = try loadIfPresent(draft.incident.id) {
            guard previous.fingerprint == fingerprint, (previous.sharePublic ?? false) == draft.shareAttachment else {
                throw FeedbackAttachmentError.busy
            }
            if FileManager.default.fileExists(atPath: previous.zip.path) {
                _ = try previous.readVerifiedZIP()
            } else if previous.uploadState == .staged && previous.receipt == nil {
                try PrivateFileWriter.writeAtomic(incomingBytes, to: previous.zip)
                previous.zipSize = incomingBytes.count
                previous.zipSHA256 = incomingSHA
            } else {
                throw FeedbackAttachmentError.tampered
            }
            if previous.notes != draft.notes {
                previous.notes = draft.notes
                try previous.save(writeDocument: false)
            } else if !FileManager.default.fileExists(atPath: previous.zip.path) || previous.zipSHA256 != incomingSHA {
                try previous.save(writeDocument: false)
            }
            return previous
        }

        let root = Self.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let count = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).count
        guard count < 100 || FileManager.default.fileExists(atPath: root.appendingPathComponent(draft.incident.id.uuidString).path) else {
            throw FeedbackAttachmentError.busy
        }
        let key = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        let job = Self(
            incident: draft.incident,
            notes: draft.notes,
            includeDiagnostics: draft.includeDiagnostics,
            document: draft.materialContext?.document ?? "",
            displayName: draft.documentName,
            fingerprint: fingerprint,
            key: key,
            sharePublic: draft.shareAttachment,
            uploadState: .staged,
            zipSize: incomingBytes.count,
            zipSHA256: incomingSHA,
            externalDocument: true
        )
        try job.save(writeDocument: true)
        try PrivateFileWriter.writeAtomic(incomingBytes, to: job.zip)
        return job
    }

    static func pruneExpired(now: Date = Date()) {
        let children = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        let nowEpoch = Int(now.timeIntervalSince1970)
        for child in children {
            guard let id = UUID(uuidString: child.lastPathComponent),
                  let job = try? load(id) else { continue }
            if job.uploadState == .uncertain || job.uploadState == .uploading {
                if now.timeIntervalSince(job.created) > 30 * 86400 {
                    try? FileManager.default.removeItem(at: job.folder)
                }
                continue
            }
            if let receipt = job.receipt, receipt.expires_at > 0, receipt.expires_at <= nowEpoch {
                try? FileManager.default.removeItem(at: job.folder)
            } else if job.uploadState == .staged, job.receipt == nil, now.timeIntervalSince(job.created) > 7 * 86400 {
                try? FileManager.default.removeItem(at: job.folder)
            }
        }
    }

    static func all() -> [Self] {
        let children = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return children.prefix(100).compactMap { UUID(uuidString: $0.lastPathComponent).flatMap { try? load($0) } }
    }

    func draft() -> IncidentDraft {
        let draft = IncidentDraft(incident)
        draft.restoreNotes(notes)
        draft.includeDiagnostics = includeDiagnostics
        draft.materialContext = FeedbackMaterialContext(
            document: document,
            sample: nil,
            originalURL: nil,
            provenance: "restored-feedback-draft",
            displayName: displayName
        )
        draft.attachmentURL = zip
        draft.restoredUpload = true
        draft.attachmentFingerprint = fingerprint
        draft.shareAttachment = sharePublic ?? false
        draft.uploadedAttachment = draft.shareAttachment && receipt?.visibility == "public" ? receipt?.url : nil
        draft.uploadedAttachmentReference = receipt?.visibility == "private" ? receipt?.reference : nil
        return draft
    }

    static func associate(incident: UUID, issue: Int) {
        guard let job = try? load(incident), !job.linked, let receipt = job.receipt else { return }
        Task {
            do {
                try await FeedbackAttachmentClient().associate(receipt, issue: issue)
                var current = try load(incident)
                guard current.key == job.key else { return }
                current.linked = true
                try current.save(writeDocument: false)
            } catch {
                // Retain capability; the next public Issue synchronization retries.
            }
        }
    }
}

/// Serializes upload and revoke operations per incident UUID so concurrent windows never race.
actor FeedbackAttachmentCoordinator {
    static let shared = FeedbackAttachmentCoordinator()

    private var active: Set<UUID> = []
    private var waiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var onAcquireWaiterQueuedForTesting: ((UUID) -> Void)?

    func setOnAcquireWaiterQueuedForTesting(_ hook: ((UUID) -> Void)?) {
        onAcquireWaiterQueuedForTesting = hook
    }

    private func acquire(_ incident: UUID) async {
        if !active.contains(incident) {
            active.insert(incident)
            return
        }
        await withCheckedContinuation { continuation in
            waiters[incident, default: []].append(continuation)
            onAcquireWaiterQueuedForTesting?(incident)
        }
    }

    private func release(_ incident: UUID) {
        if var queue = waiters[incident], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty { waiters.removeValue(forKey: incident) } else { waiters[incident] = queue }
            next.resume()
        } else {
            active.remove(incident)
        }
    }

    func upload(
        incident: UUID,
        expectedKey: String,
        expectedSHA256: String,
        sharePublic: Bool,
        client: FeedbackAttachmentClient
    ) async throws -> FeedbackAttachmentReceipt {
        await acquire(incident)
        defer { release(incident) }

        var job = try FeedbackAttachmentJob.load(incident)
        guard job.key == expectedKey else { throw FeedbackAttachmentError.busy }
        let bytes = try job.readVerifiedZIP()
        guard FeedbackAttachmentClient.digest(bytes) == expectedSHA256 else {
            throw FeedbackAttachmentError.tampered
        }
        job.uploadState = .uploading
        try job.save(writeDocument: false)

        do {
            let receipt = try await client.upload(bytes, incident: incident, key: job.key, sharePublic: sharePublic)
            job.receipt = receipt
            job.uploadState = .uploaded
            try job.save(writeDocument: false)
            return receipt
        } catch {
            job.uploadState = .uncertain
            try? job.save(writeDocument: false)
            throw error
        }
    }

    func revoke(
        incident: UUID,
        client: FeedbackAttachmentClient
    ) async throws -> FeedbackAttachmentRevokeOutcome {
        await acquire(incident)
        defer { release(incident) }

        guard let job = try FeedbackAttachmentJob.loadIfPresent(incident) else {
            return .nothingToRevoke
        }
        let receipt: FeedbackAttachmentReceipt?
        if let saved = job.receipt {
            receipt = saved
        } else if let size = job.zipSize, let sha = job.zipSHA256 {
            receipt = try await client.lookup(size: size, sha256: sha, key: job.key)
        } else if let bytes = try? BoundedFileReader.read(job.zip, maxBytes: 25 * 1024 * 1024, rejectSymlink: true) {
            receipt = try await client.lookup(bytes, key: job.key)
        } else {
            receipt = nil
        }

        if let receipt {
            try await client.delete(receipt)
            try FileManager.default.removeItem(at: job.folder)
            return .serverRevoked
        }
        try FileManager.default.removeItem(at: job.folder)
        return .localOnlyCleaned
    }
}
