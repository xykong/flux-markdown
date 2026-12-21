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
        self.id=id; self.url=url; self.size=size; self.sha256=sha256; self.delete_token=delete_token; self.expires_at=expires_at; self.visibility=visibility; self.schema_version=schema_version
    }
    init(from decoder: Decoder) throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        id=try c.decode(String.self,forKey:.id); url=try c.decodeIfPresent(URL.self,forKey:.url)
        size=try c.decode(Int.self,forKey:.size);sha256=try c.decode(String.self,forKey:.sha256)
        delete_token=try c.decode(String.self,forKey:.delete_token);expires_at=try c.decode(Int.self,forKey:.expires_at)
        visibility=try c.decodeIfPresent(String.self,forKey:.visibility) ?? (url == nil ? "private" : "public")
        schema_version=try c.decodeIfPresent(Int.self,forKey:.schema_version)
    }
    func valid(size: Int, sha: String) -> Bool {
        guard Self.hex(id),Self.hex(delete_token),Self.hex(sha256),self.size == size,sha256 == sha else { return false }
        if visibility == "private" { return url == nil }
        guard visibility == "public",let url else { return false }
        let name=url.lastPathComponent
        guard name.hasSuffix(".zip") else { return false }
        let token=String(name.dropLast(4))
        return Self.hex(token) && url.absoluteString == "https://t.xykong.cc/feedback/files/\(token).zip"
    }
    static func hex(_ value: String) -> Bool { value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
}
enum FeedbackAttachmentError: Error, Equatable { case invalid, http(Int), tooLarge, busy, tampered, unreadableJournal }

/// Fixed HTTPS origin, no cookies, credentials or redirects. The complete downloaded
/// public bytes must match the ZIP before publishing its link. Private receipts
/// are verified by the service; this client never downloads private data.
private final class FeedbackNoRedirect: NSObject, URLSessionTaskDelegate {
    static let shared = FeedbackNoRedirect()
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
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
    private var session: URLSession!
    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpCookieStorage = nil; configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 90; configuration.timeoutIntervalForResource = 180
        session = URLSession(configuration: configuration, delegate: FeedbackNoRedirect.shared, delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private func request(_ path: String, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: "https://t.xykong.cc/feedback/" + path)!); r.httpMethod = method; r.httpBody = body
        r.setValue("FluxMarkdown-Feedback", forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { r.setValue(value, forHTTPHeaderField: key) }; return r
    }
    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        try Task.checkCancellation()
        let box = CancelableDataTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error { continuation.resume(throwing: error); return }
                    guard let response = response as? HTTPURLResponse, response.url == request.url, let data, data.count <= 25 * 1024 * 1024 else {
                        continuation.resume(throwing: FeedbackAttachmentError.invalid); return
                    }
                    continuation.resume(returning: (data, response.statusCode))
                }
                box.bind(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }
    func upload(_ bytes: Data, incident: UUID, key: String, sharePublic: Bool = false) async throws -> FeedbackAttachmentReceipt {
        guard !bytes.isEmpty, bytes.count <= 25 * 1024 * 1024, FeedbackAttachmentReceipt.hex(key) else { throw FeedbackAttachmentError.tooLarge }
        let sha = Self.digest(bytes)
        // Every retry reconciles the original capability first, including after a timeout/restart.
        let (statusData, status) = try await send(request("uploads", headers: ["X-Upload-Key": key]))
        let data: Data
        if status == 200 { data = statusData }
        else if status == 404 {
            try Task.checkCancellation()
            let (posted, code) = try await send(request("uploads", method: "POST", headers: ["Content-Type": "application/zip", "X-Incident-ID": incident.uuidString, "X-Upload-Key": key, "X-Content-SHA256": sha, "X-Attachment-Visibility": sharePublic ? "public" : "private"], body: bytes))
            guard code == 200 else { throw FeedbackAttachmentError.http(code) }; data = posted
        } else { throw FeedbackAttachmentError.http(status) }
        let receipt = try JSONDecoder().decode(FeedbackAttachmentReceipt.self, from: data)
        guard receipt.schema_version == 2, receipt.visibility == (sharePublic ? "public" : "private"), receipt.valid(size: bytes.count, sha: sha) else { throw FeedbackAttachmentError.invalid }
        guard sharePublic, let url = receipt.url else { return receipt }
        try Task.checkCancellation()
        let (download, code) = try await send(request("files/\(url.lastPathComponent)"))
        guard code == 200, download.count == bytes.count, Self.digest(download) == sha else { throw FeedbackAttachmentError.invalid }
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
    func delete(_ receipt: FeedbackAttachmentReceipt) async throws {
        guard receipt.valid(size: receipt.size, sha: receipt.sha256) else { throw FeedbackAttachmentError.invalid }
        let (_, code) = try await send(request("objects/\(receipt.id)", method: "DELETE", headers: ["X-Delete-Token": receipt.delete_token]))
        guard code == 204 || code == 404 else { throw FeedbackAttachmentError.http(code) }
    }
    func associate(_ receipt: FeedbackAttachmentReceipt, issue: Int) async throws {
        guard receipt.valid(size: receipt.size, sha: receipt.sha256) else { throw FeedbackAttachmentError.invalid }
        let data = try JSONSerialization.data(withJSONObject: ["issue": issue])
        let (_, code) = try await send(request("objects/\(receipt.id)/issue", method: "POST", headers: ["X-Delete-Token": receipt.delete_token, "Content-Type": "application/json"], body: data))
        guard code == 204 else { throw FeedbackAttachmentError.http(code) }
    }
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

    var effectiveUploadState: UploadState {
        if let uploadState { return uploadState }
        return receipt != nil ? .uploaded : .staged
    }
    var effectiveRevision: Int { revision ?? 1 }
    var effectiveMode: String { mode ?? "document" }

    static let jobsDidChange = Notification.Name("FluxMarkdown.FeedbackAttachmentJobsChanged")
    static let maxMetadataBytes = 256 * 1024
    static let maxArchiveBytes = 25 * 1024 * 1024
    static var directoryOverride: URL?
    static var root: URL { directoryOverride ?? SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("FeedbackUploads", isDirectory: true) }
    var folder: URL { Self.root.appendingPathComponent(incident.id.uuidString, isDirectory: true) }
    var zip: URL { folder.appendingPathComponent("reproduction.zip") }
    var documentFile: URL { folder.appendingPathComponent("document.txt") }

    enum CodingKeys: String, CodingKey {
        case incident, notes, includeDiagnostics, document, displayName, fingerprint, key
        case receipt, sharePublic, opened, linked, created, zipSHA256, zipSize, uploadState, revision, mode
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
        mode: String? = nil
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
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(incident, forKey: .incident)
        try c.encode(notes, forKey: .notes)
        try c.encode(includeDiagnostics, forKey: .includeDiagnostics)
        // Store bulk document in document.txt so job.json stays small regardless of escaping expansion.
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
    }

    private static func decodeMetadata(from url: URL, expectedID: UUID) throws -> Self {
        let data: Data
        do {
            // Legacy jobs embedded document inline up to 32 MiB; new jobs keep job.json tiny (< 256 KiB).
            data = try BoundedFileReader.read(url, maxBytes: 32 * 1024 * 1024, rejectSymlink: true)
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            throw FeedbackAttachmentError.tooLarge
        }
        let job = try JSONDecoder().decode(Self.self, from: data)
        guard job.incident.id == expectedID, job.incident.isValid, FeedbackAttachmentReceipt.hex(job.key) else {
            throw FeedbackAttachmentError.invalid
        }
        return job
    }

    /// Loads small capability metadata only without reading `document.txt`.
    static func loadMetadata(_ id: UUID) throws -> Self {
        let url = root.appendingPathComponent(id.uuidString).appendingPathComponent("job.json")
        return try decodeMetadata(from: url, expectedID: id)
    }

    /// Loads full job including externalized `document.txt`.
    static func load(_ id: UUID) throws -> Self {
        var job = try loadMetadata(id)
        if job.document.isEmpty && FileManager.default.fileExists(atPath: job.documentFile.path) {
            let docData = try BoundedFileReader.read(job.documentFile, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true)
            guard let text = String(data: docData, encoding: .utf8) else {
                throw FeedbackAttachmentError.invalid
            }
            job.document = text
        }
        return job
    }

    /// Distinguishes an absent job folder from a corrupt, oversized, or unreadable journal.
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
        try FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Self.root.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        if writeDocument {
            try PrivateFileWriter.writeAtomic(Data(document.utf8), to: documentFile)
        }
        let encoded = try JSONEncoder().encode(self)
        guard encoded.count <= Self.maxMetadataBytes else { throw FeedbackAttachmentError.tooLarge }
        try PrivateFileWriter.writeAtomic(encoded, to: folder.appendingPathComponent("job.json"))
        Self.postJobsDidChange()
    }

    func readVerifiedZIP() throws -> Data {
        let bytes: Data
        do {
            bytes = try BoundedFileReader.read(zip, maxBytes: Self.maxArchiveBytes, rejectSymlink: true)
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            throw FeedbackAttachmentError.tooLarge
        }
        guard !bytes.isEmpty else { throw FeedbackAttachmentError.tampered }
        if let expectedSize = zipSize, bytes.count != expectedSize {
            throw FeedbackAttachmentError.tampered
        }
        if let expectedSHA = zipSHA256, FeedbackAttachmentClient.digest(bytes) != expectedSHA {
            throw FeedbackAttachmentError.tampered
        }
        return bytes
    }

    static func prepare(_ draft: IncidentDraft, zip: URL) throws -> Self {
        pruneExpired()
        let candidateBytes: Data
        do {
            candidateBytes = try BoundedFileReader.read(zip, maxBytes: maxArchiveBytes, rejectSymlink: true)
        } catch let error as CocoaError where error.code == .fileReadTooLarge {
            throw FeedbackAttachmentError.tooLarge
        }
        guard !candidateBytes.isEmpty else { throw FeedbackAttachmentError.invalid }
        let candidateSHA = FeedbackAttachmentClient.digest(candidateBytes)
        let candidateSize = candidateBytes.count
        let fingerprint = draft.attachmentFingerprint ?? FeedbackAttachmentClient.digest(Data((draft.materialContext?.document ?? "").utf8) + Data(draft.report.utf8))

        if var previous = try loadIfPresent(draft.incident.id) {
            if previous.fingerprint == fingerprint && (previous.sharePublic ?? false) == draft.shareAttachment {
                if FileManager.default.fileExists(atPath: previous.zip.path) {
                    let verified = try previous.readVerifiedZIP()
                    var changed = false
                    if previous.zipSHA256 == nil || previous.zipSize == nil {
                        previous.zipSHA256 = FeedbackAttachmentClient.digest(verified)
                        previous.zipSize = verified.count
                        changed = true
                    }
                    if previous.notes != draft.notes {
                        previous.notes = draft.notes
                        previous.revision = previous.effectiveRevision + 1
                        changed = true
                    }
                    if changed { try previous.save(writeDocument: false) }
                    return previous
                } else if previous.effectiveUploadState == .staged && previous.receipt == nil {
                    // Repair an interrupted local staging under the original key before any upload occurred.
                    try PrivateFileWriter.writeAtomic(candidateBytes, to: previous.zip)
                    previous.zipSHA256 = candidateSHA
                    previous.zipSize = candidateSize
                    previous.notes = draft.notes
                    previous.revision = previous.effectiveRevision + 1
                    try previous.save(writeDocument: true)
                    return try load(draft.incident.id)
                } else {
                    throw FeedbackAttachmentError.tampered
                }
            }
            // Retain any already prepared/uploaded revision and its delete capability rather than overwriting it.
            throw FeedbackAttachmentError.busy
        }

        let root = Self.root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let activeCount = (try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }.count
        guard activeCount < 100 else { throw FeedbackAttachmentError.busy }

        let key = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        let documentText = draft.materialContext?.document ?? ""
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
            mode: draft.materialContext?.mode ?? "document"
        )

        // Stage a complete private job directory atomically before exposing it under the incident UUID.
        let staging = root.appendingPathComponent(".staging-\(draft.incident.id.uuidString)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: staging) } }

        let stagedDoc = staging.appendingPathComponent("document.txt")
        let stagedZip = staging.appendingPathComponent("reproduction.zip")
        let stagedMeta = staging.appendingPathComponent("job.json")

        try PrivateFileWriter.writeAtomic(Data(documentText.utf8), to: stagedDoc)
        try PrivateFileWriter.writeAtomic(candidateBytes, to: stagedZip)
        let metaData = try JSONEncoder().encode(job)
        guard metaData.count <= maxMetadataBytes else { throw FeedbackAttachmentError.tooLarge }
        try PrivateFileWriter.writeAtomic(metaData, to: stagedMeta)

        // Verify round-trip readability in staging before making the directory live.
        let verifiedMeta = try decodeMetadata(from: stagedMeta, expectedID: draft.incident.id)
        let verifiedDoc = try BoundedFileReader.read(stagedDoc, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true)
        guard String(data: verifiedDoc, encoding: .utf8) == documentText else { throw FeedbackAttachmentError.invalid }
        let verifiedZip = try BoundedFileReader.read(stagedZip, maxBytes: maxArchiveBytes, rejectSymlink: true)
        guard verifiedZip.count == candidateSize, FeedbackAttachmentClient.digest(verifiedZip) == candidateSHA,
              verifiedMeta.key == key else { throw FeedbackAttachmentError.invalid }

        try FileManager.default.moveItem(at: staging, to: job.folder)
        committed = true
        Self.postJobsDidChange()
        return try load(draft.incident.id)
    }

    /// Removes confirmed-expired, revoked, or stale never-submitted staging folders without destroying live delete capabilities.
    static func pruneExpired(now: Date = Date()) {
        guard FileManager.default.fileExists(atPath: root.path),
              let children = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
              ) else { return }
        var removedAny = false
        for child in children {
            let name = child.lastPathComponent
            if name.hasPrefix(".staging-") {
                if let vals = try? child.resourceValues(forKeys: [.contentModificationDateKey]),
                   let date = vals.contentModificationDate, date < now.addingTimeInterval(-3600) {
                    try? FileManager.default.removeItem(at: child)
                }
                continue
            }
            guard let id = UUID(uuidString: name),
                  let job = try? loadMetadata(id) else { continue }
            let shouldRemove: Bool
            if job.effectiveUploadState == .revoked {
                shouldRemove = true
            } else if let receipt = job.receipt {
                // Only prune after server expiry has clearly elapsed (1h grace buffer).
                let expiry = Date(timeIntervalSince1970: TimeInterval(receipt.expires_at))
                shouldRemove = expiry < now.addingTimeInterval(-3600)
            } else if job.effectiveUploadState == .staged {
                shouldRemove = job.created < now.addingTimeInterval(-7 * 86400)
            } else {
                // Keep `.uploading` / `.uncertain` jobs so reconciliation & deletion remain possible.
                shouldRemove = false
            }
            if shouldRemove {
                try? FileManager.default.removeItem(at: child)
                removedAny = true
            }
        }
        if removedAny { postJobsDidChange() }
    }

    /// Lightweight listing for startup restoration and the upload manager UI (never loads 20 MB document text).
    static func allMetadata() -> [Self] {
        let children = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return children
            .compactMap { UUID(uuidString: $0.lastPathComponent).flatMap { try? loadMetadata($0) } }
            .sorted { $0.created > $1.created }
    }

    static func all() -> [Self] {
        let children = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return children.prefix(100)
            .compactMap { UUID(uuidString: $0.lastPathComponent).flatMap { try? load($0) } }
            .sorted { $0.created > $1.created }
    }

    func draft() -> IncidentDraft {
        var resolvedDocument = document
        if resolvedDocument.isEmpty,
           FileManager.default.fileExists(atPath: documentFile.path),
           let docData = try? BoundedFileReader.read(documentFile, maxBytes: FeedbackReproduction.inputLimit, rejectSymlink: true),
           let text = String(data: docData, encoding: .utf8) {
            resolvedDocument = text
        }
        let draft = IncidentDraft(incident)
        draft.restoreNotes(notes)
        draft.includeDiagnostics = includeDiagnostics
        draft.materialContext = FeedbackMaterialContext(
            document: resolvedDocument,
            sample: nil,
            originalURL: nil,
            provenance: "restored-feedback-draft",
            displayName: displayName,
            mode: effectiveMode
        )
        draft.attachmentURL = zip
        draft.restoredUpload = true
        draft.attachmentFingerprint = fingerprint
        draft.attachmentZipSHA256 = zipSHA256
        draft.shareAttachment = sharePublic ?? false
        draft.uploadedAttachment = draft.shareAttachment && receipt?.visibility == "public" ? receipt?.url : nil
        draft.uploadedAttachmentReference = receipt?.visibility == "private" ? receipt?.reference : nil
        return draft
    }

    static func associate(incident: UUID, issue: Int) {
        Task {
            await FeedbackAttachmentCoordinator.shared.associate(incident: incident, issue: issue)
        }
    }

    fileprivate static func postJobsDidChange() {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: jobsDidChange, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: jobsDidChange, object: nil)
            }
        }
    }
}

/// Serializes upload, reconciliation, association, and revocation per incident UUID across windows
/// so a closed window's in-flight POST can never race a reopened window's Delete or replacement.
actor FeedbackAttachmentCoordinator {
    static let shared = FeedbackAttachmentCoordinator()

    private var activeQueues: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var busyIncidents: Set<UUID> = []

    private func acquire(_ incident: UUID) async {
        if !busyIncidents.contains(incident) {
            busyIncidents.insert(incident)
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            activeQueues[incident, default: []].append(cont)
        }
    }

    private func release(_ incident: UUID) {
        if var waiters = activeQueues[incident], !waiters.isEmpty {
            let next = waiters.removeFirst()
            activeQueues[incident] = waiters.isEmpty ? nil : waiters
            next.resume()
        } else {
            busyIncidents.remove(incident)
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

        try Task.checkCancellation()
        var job = try FeedbackAttachmentJob.load(incident)
        guard job.key == expectedKey,
              (job.sharePublic ?? false) == sharePublic,
              job.effectiveUploadState != .revoked else {
            throw FeedbackAttachmentError.busy
        }
        let bytes = try job.readVerifiedZIP()
        guard FeedbackAttachmentClient.digest(bytes) == expectedSHA256 else {
            throw FeedbackAttachmentError.tampered
        }
        if job.receipt == nil {
            job.uploadState = .uploading
            job.revision = job.effectiveRevision + 1
            try job.save(writeDocument: false)
        }

        do {
            let receipt = try await client.upload(bytes, incident: job.incident.id, key: job.key, sharePublic: sharePublic)
            // Always persist a confirmed server receipt (preserving delete_token) if this key is still current.
            if var current = try? FeedbackAttachmentJob.load(incident),
               current.key == expectedKey,
               current.effectiveUploadState != .revoked {
                current.receipt = receipt
                current.uploadState = .uploaded
                current.revision = current.effectiveRevision + 1
                try current.save(writeDocument: false)
            }
            return receipt
        } catch {
            // Preserve the capability key durably under `.uncertain` so retry/revoke always reconciles with the server.
            if var current = try? FeedbackAttachmentJob.load(incident),
               current.key == expectedKey,
               current.receipt == nil,
               current.effectiveUploadState != .revoked {
                current.uploadState = .uncertain
                current.revision = current.effectiveRevision + 1
                try? current.save(writeDocument: false)
            }
            throw error
        }
    }

    func revoke(incident: UUID, client: FeedbackAttachmentClient) async throws {
        await acquire(incident)
        defer { release(incident) }

        guard var job = try FeedbackAttachmentJob.loadIfPresent(incident) else { return }
        if job.effectiveUploadState == .staged && job.receipt == nil {
            try FileManager.default.removeItem(at: job.folder)
            FeedbackAttachmentJob.postJobsDidChange()
            return
        }

        let receipt: FeedbackAttachmentReceipt?
        if let saved = job.receipt {
            receipt = saved
        } else if let bytes = try? job.readVerifiedZIP() {
            receipt = try await client.lookup(bytes, key: job.key)
        } else if let size = job.zipSize, let sha = job.zipSHA256 {
            receipt = try await client.lookup(size: size, sha256: sha, key: job.key)
        } else {
            throw FeedbackAttachmentError.tampered
        }

        if let receipt {
            try await client.delete(receipt)
        }
        job.uploadState = .revoked
        job.revision = job.effectiveRevision + 1
        try? job.save(writeDocument: false)
        try FileManager.default.removeItem(at: job.folder)
        FeedbackAttachmentJob.postJobsDidChange()
    }

    func associate(incident: UUID, issue: Int, client: FeedbackAttachmentClient = FeedbackAttachmentClient()) async {
        await acquire(incident)
        defer { release(incident) }

        guard let job = try? FeedbackAttachmentJob.loadMetadata(incident),
              !job.linked,
              job.effectiveUploadState == .uploaded,
              let receipt = job.receipt else { return }
        let expectedKey = job.key
        let expectedRevision = job.effectiveRevision
        do {
            try await client.associate(receipt, issue: issue)
            guard var current = try? FeedbackAttachmentJob.loadMetadata(incident),
                  current.key == expectedKey,
                  current.effectiveRevision == expectedRevision,
                  current.effectiveUploadState == .uploaded else { return }
            current.linked = true
            current.revision = current.effectiveRevision + 1
            try current.save(writeDocument: false)
        } catch {
            // Retain capability; the next public Issue synchronization retries.
        }
    }
}
