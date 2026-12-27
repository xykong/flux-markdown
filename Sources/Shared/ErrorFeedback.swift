import AppKit
import os.log

final class IncidentDraft {
    var incident: ErrorIncident
    var includeDiagnostics = true
    var notes = ""
    var customDiagnostics: String? = nil
    var textEditRevision: UInt64 = 0
    var diagnosticsEditRevision: UInt64 = 0
    /// Separate revision tracking diagnostic *content* edits/resets/regenerations independently
    /// from the `includeDiagnostics` opt-in/opt-out choice revision (H11-01).
    var diagnosticsContentRevision: UInt64 = 0
    var explicitDiagnosticsChoice = false
    /// H33-02: Tracks whether the user explicitly edited `customDiagnostics` separately from
    /// `includeDiagnostics` so saving the oldest draft still retains unique edited diagnostics
    /// even when a saved version opted out of diagnostic inclusion.
    var userEditedDiagnostics = false
    var requiresDiagnosticsReview = false
    var materialRevision: UInt64 = 0
    var explicitMaterialSelection = false
    /// Set by `FeedbackAttachmentJob.draft()` when a persisted job's `document.txt` (and any legacy
    /// inline document) is missing on disk, distinct from a genuinely empty 0-byte file (Q29-22).
    var restoredSourceDocumentMissing = false
    private var didPrepareDefaultContent = false
    private var explicitIncludeDocumentChoice = false
    var materialContext: FeedbackMaterialContext? {
        didSet {
            if !explicitIncludeDocumentChoice {
                let hasDoc = materialContext?.document != nil
                includeDocument = hasDoc
                explicitIncludeDocumentChoice = false
            }
        }
    }
    /// Defaults to false when no document material is attached (S5-26, H5-16); automatically enabled
    /// when a document `materialContext` is populated unless the user explicitly excluded it.
    var includeDocument = false {
        didSet { explicitIncludeDocumentChoice = true }
    }
    var hasExplicitIncludeDocumentChoice: Bool { explicitIncludeDocumentChoice }
    var attachmentURL: URL?
    var shareAttachment = false
    var uploadedAttachmentReference: String?
    var uploadedAttachment: URL?
    /// Package fingerprint & visibility bound to the confirmed upload receipt so editing diagnostics,
    /// notes, or adopting a new local ZIP invalidates the outward Copy/Save reference while keeping
    /// `preparedAttachmentJobKey` available for deletion (Q20-01).
    var uploadedAttachmentFingerprint: String?
    var uploadedAttachmentVisibility: String?
    /// QS-04: Records `FeedbackAttachmentCoordinator.currentRevocationGeneration(for:)` at the
    /// time an upload receipt was attached so a deleted attachment can never be exported from a
    /// stale cached draft even after its report window has closed.
    var uploadedAttachmentRevocationGeneration: UInt64?

    func clearUploadedReceipt() {
        uploadedAttachment = nil
        uploadedAttachmentReference = nil
        uploadedAttachmentFingerprint = nil
        uploadedAttachmentVisibility = nil
        uploadedAttachmentRevocationGeneration = nil
    }

    var isUploadedReceiptRevocationCurrent: Bool {
        guard let capturedGen = uploadedAttachmentRevocationGeneration else { return true }
        return FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incident.id) == capturedGen
    }

    var effectiveUploadedAttachmentURL: URL? {
        guard includeDocument, shareAttachment, isUploadedReceiptRevocationCurrent, let url = uploadedAttachment else { return nil }
        if let uploadedFP = uploadedAttachmentFingerprint, attachmentFingerprint != uploadedFP { return nil }
        if let vis = uploadedAttachmentVisibility, vis != "public" { return nil }
        return url
    }

    var effectiveUploadedAttachmentReference: String? {
        guard includeDocument, !shareAttachment, isUploadedReceiptRevocationCurrent, let ref = uploadedAttachmentReference else { return nil }
        if let uploadedFP = uploadedAttachmentFingerprint, attachmentFingerprint != uploadedFP { return nil }
        if let vis = uploadedAttachmentVisibility, vis != "private" { return nil }
        return ref
    }
    var attachmentResources: [URL] = []
    var attachmentFingerprint: String?
    var attachmentZipSHA256: String?
    /// True ONLY after the referenced attachment ZIP has been freshly built or byte-verified via
    /// `readVerifiedZIP()` in this session; prevents corrupt restored ZIPs from appearing ready (Q8-08).
    var attachmentZipVerified = false
    var lastPreparedResourceDigests: [String: String] = [:]
    var preparedAttachmentJobKey: String?
    /// Tracks which bucket key owns the currently displayed notes independently of
    /// `preparedAttachmentJobKey` so round-robin cycling across 3+ archived drafts never
    /// overwrites an unsent draft bucket (Q13-04).
    var displayedNotesBucketKey: String?
    /// Preserves prior unsent notes keyed by job key when My Feedback switches a cached incident to
    /// a replacement persisted attachment job (H9-33).
    var archivedUnrelatedJobNotes: [String: String] = [:]
    var restoredUpload = false
    /// Non-empty when a Quick Look handoff requested document material that could not be consumed (Q7-19).
    var handoffMaterialUnavailableNotice: String?
    /// Bounded allowlisted reason for unavailable handoff material forwarded across Quick Look -> Host review (Q30-18).
    var handoffMaterialUnavailableReason: String?
    /// Typed retry identity for Quick Look handoffs so unchanged retries coalesce onto one broker/host
    /// operation while real edits (including toggling `includeDiagnostics`) mint a fresh ID (Q14-06, Q26-08).
    struct QuickLookOperationKey: Hashable {
        let transport: ErrorFeedback.QuickLookFeedbackTransport
        let includeDiagnostics: Bool
        let includeDocument: Bool
        let materialRevision: UInt64
        let notes: String
        let sample: String?
        let sourceFormat: FeedbackDocumentFormat?
        let windowScope: FeedbackPreviewWindowScope?
        let startLineOffset: Int?
        let startLineUnknown: Bool?
    }

    private var quickLookOperationIDsByKey: [QuickLookOperationKey: UUID] = [:]

    func quickLookOperationID(for key: QuickLookOperationKey) -> UUID {
        if let existing = quickLookOperationIDsByKey[key] {
            return existing
        }
        let created = UUID()
        quickLookOperationIDsByKey[key] = created
        return created
    }

    func clearQuickLookOperationID(for key: QuickLookOperationKey) {
        quickLookOperationIDsByKey.removeValue(forKey: key)
    }
    var documentName: String { materialContext?.displayName ?? materialContext?.originalURL?.lastPathComponent ?? "document.md" }
    var diagnosticsText: String { customDiagnostics ?? incident.report }
    var customDiagnosticsDigest: String? {
        guard includeDiagnostics, let edited = customDiagnostics else { return nil }
        return FeedbackAttachmentClient.digest(Data(edited.utf8))
    }
    func prepareDefaultContent() {
        guard !didPrepareDefaultContent else { return }; didPrepareDefaultContent = true
        guard notes.isEmpty else { return }
        guard incident.kind != .general else { return }
        notes = ErrorFeedback.text("Observed problem:") + " " + ErrorFeedback.text(incident.displayTitle)
            + "\n" + ErrorFeedback.text("Source:") + " " + incident.source.rawValue
            + "\n" + ErrorFeedback.text("Operation:") + " " + incident.kind.rawValue
            + "\n" + ErrorFeedback.text("Failure category:") + " " + (incident.reason?.rawValue ?? "operationFailed")
            + "\n" + ErrorFeedback.text("App version:") + " " + (incident.environment["appVersion"] ?? "unknown")
    }
    func restoreNotes(_ value: String) { notes = value; didPrepareDefaultContent = true }
    /// Test-only isolation hook so feedback tests never touch or prune the live temp attachment directory (P2-16).
    static var attachmentDirectoryOverride: URL?
    static var attachmentDirectory: URL { attachmentDirectoryOverride ?? FileManager.default.temporaryDirectory.appendingPathComponent("FluxMarkdown-FeedbackAttachments", isDirectory: true) }
    static let maxTemporaryAttachmentBytes: UInt64 = 128 * 1024 * 1024

    /// Removes a superseded temporary preparation directory ONLY if it resides strictly inside
    /// `attachmentDirectory` (never touching persisted journal directories under Application Support) (Q8-09).
    static func retireTemporaryAttachment(at zipURL: URL?, in root: URL = IncidentDraft.attachmentDirectory) {
        guard let zipURL else { return }
        let prepDir = zipURL.deletingLastPathComponent().standardizedFileURL
        let rootStd = root.standardizedFileURL.path
        let rootPrefix = rootStd.hasSuffix("/") ? rootStd : rootStd + "/"
        guard prepDir.path.hasPrefix(rootPrefix), prepDir.path != rootStd else { return }
        try? FileManager.default.removeItem(at: prepDir)
        let incidentDir = prepDir.deletingLastPathComponent().standardizedFileURL
        if incidentDir.path.hasPrefix(rootPrefix),
           let remaining = try? FileManager.default.contentsOfDirectory(atPath: incidentDir.path),
           remaining.isEmpty {
            try? FileManager.default.removeItem(at: incidentDir)
        }
    }

    /// Thread-safe reference count of live temporary preparation directories currently owned by
    /// open `IncidentReportWindow` instances or active preparations so sweeps never delete a
    /// reviewed ZIP while its window is still open (Q12-18).
    private static let activeTempDirLock = NSLock()
    private static var activeTempDirCounts: [String: Int] = [:]

    private static func normalizedTempPrepDirPath(for zipOrDirURL: URL) -> String {
        let std = zipOrDirURL.standardizedFileURL
        if std.lastPathComponent == "FluxMarkdown-reproduction.zip" {
            return std.deletingLastPathComponent().standardizedFileURL.path
        }
        return std.path
    }

    static func retainActiveTemporaryAttachmentDirectory(for url: URL) {
        let key = normalizedTempPrepDirPath(for: url)
        activeTempDirLock.lock()
        activeTempDirCounts[key, default: 0] += 1
        activeTempDirLock.unlock()
    }

    static func releaseActiveTemporaryAttachmentDirectory(for url: URL) {
        let key = normalizedTempPrepDirPath(for: url)
        activeTempDirLock.lock()
        if let count = activeTempDirCounts[key] {
            if count <= 1 {
                activeTempDirCounts.removeValue(forKey: key)
            } else {
                activeTempDirCounts[key] = count - 1
            }
        }
        activeTempDirLock.unlock()
    }

    static func activeTemporaryAttachmentDirectoryPaths() -> Set<String> {
        activeTempDirLock.lock()
        defer { activeTempDirLock.unlock() }
        return Set(activeTempDirCounts.keys)
    }

    /// Sweeps expired (>24h) and over-budget leaf preparation folders under `attachmentDirectory`,
    /// checking each leaf prep folder's modification time so repeated preparations under one
    /// incident cannot indefinitely refresh the parent folder's mtime (Q8-09). Atomically excludes
    /// directories currently owned by open report windows or in-flight preparations (Q12-18).
    static func sweepTemporaryAttachments(
        in root: URL = IncidentDraft.attachmentDirectory,
        excluding keptDirs: Set<URL> = [],
        maxAge: TimeInterval = 86400,
        maxTotalBytes: UInt64 = IncidentDraft.maxTemporaryAttachmentBytes,
        now: Date = Date()
    ) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }
        guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { return }
        var keptPaths = Set(keptDirs.map { $0.standardizedFileURL.path })
        keptPaths.formUnion(activeTemporaryAttachmentDirectoryPaths())
        let cutoff = now.addingTimeInterval(-maxAge)
        var survivors: [(url: URL, date: Date, bytes: UInt64)] = []
        guard let incidentFolders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]) else { return }
        for incidentDir in incidentFolders where UUID(uuidString: incidentDir.lastPathComponent) != nil {
            guard let children = try? fm.contentsOfDirectory(at: incidentDir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]) else { continue }
            var hadValidPrepChild = false
            for child in children where UUID(uuidString: child.lastPathComponent) != nil {
                hadValidPrepChild = true
                let stdPath = child.standardizedFileURL.path
                let mtime = (try? child.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if !keptPaths.contains(stdPath) && mtime < cutoff {
                    try? fm.removeItem(at: child)
                    continue
                }
                let zip = child.appendingPathComponent("FluxMarkdown-reproduction.zip")
                let size = UInt64((try? fm.attributesOfItem(atPath: zip.path)[.size] as? NSNumber)?.int64Value ?? 0)
                if !keptPaths.contains(stdPath) {
                    survivors.append((child, mtime, size))
                }
            }
            if !hadValidPrepChild {
                let mtime = (try? incidentDir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if mtime < cutoff { try? fm.removeItem(at: incidentDir) }
            } else if let remaining = try? fm.contentsOfDirectory(atPath: incidentDir.path), remaining.isEmpty {
                try? fm.removeItem(at: incidentDir)
            }
        }
        var total = survivors.reduce(UInt64(0)) { $0 &+ $1.bytes }
        if total > maxTotalBytes {
            for item in survivors.sorted(by: { $0.date < $1.date }) {
                guard total > maxTotalBytes else { break }
                try? fm.removeItem(at: item.url)
                total = total >= item.bytes ? total - item.bytes : 0
                let parent = item.url.deletingLastPathComponent()
                if let remaining = try? fm.contentsOfDirectory(atPath: parent.path), remaining.isEmpty {
                    try? fm.removeItem(at: parent)
                }
            }
        }
    }

    func prepareDocumentAttachment(
        in root: URL = IncidentDraft.attachmentDirectory,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> URL {
        if shouldCancel?() == true { throw CancellationError() }
        guard includeDocument, let document = materialContext?.document else { throw CocoaError(.fileReadNoSuchFile) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        Self.sweepTemporaryAttachments(in: root)
        let incidentFolder = root.appendingPathComponent(incident.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: incidentFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: incidentFolder.path)
        // Give each preparation its own immutable private directory so concurrent/reopened preparations never overwrite a reviewed ZIP.
        let prepFolder = incidentFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: prepFolder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        Self.retainActiveTemporaryAttachmentDirectory(for: prepFolder)
        var succeeded = false
        defer {
            Self.releaseActiveTemporaryAttachmentDirectory(for: prepFolder)
            if !succeeded {
                try? FileManager.default.removeItem(at: prepFolder)
            }
        }
        if shouldCancel?() == true { throw CancellationError() }
        let mode = materialContext?.mode ?? "document"
        let package = try FeedbackReproduction.prepare(
            source: document,
            mode: mode,
            diagnostics: includeDiagnostics ? report : "",
            incident: incident.id,
            originalURL: materialContext?.originalURL,
            resources: attachmentResources,
            provenance: materialContext?.provenance ?? "unknown",
            sourceFormat: materialContext?.sourceFormat ?? FeedbackDocumentFormat.infer(from: materialContext?.originalURL, displayName: materialContext?.displayName),
            windowScope: materialContext?.windowScope ?? .full,
            startLineOffset: materialContext?.startLineOffset ?? 0,
            startLineUnknown: materialContext?.startLineUnknown ?? false,
            shouldCancel: shouldCancel
        )
        if shouldCancel?() == true { throw CancellationError() }
        let url = prepFolder.appendingPathComponent("FluxMarkdown-reproduction.zip")
        try package.writeZIP(to: url, shouldCancel: shouldCancel)
        if shouldCancel?() == true { throw CancellationError() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let zipBytes = try BoundedFileReader.read(url, maxBytes: FeedbackAttachmentJob.maxArchiveBytes, rejectSymlink: true)
        if shouldCancel?() == true { throw CancellationError() }
        attachmentURL = url
        attachmentZipSHA256 = FeedbackAttachmentClient.digest(zipBytes)
        attachmentZipVerified = true
        attachmentFingerprint = Self.packageFingerprint(package)
        lastPreparedResourceDigests = Self.resourceDigests(package)
        succeeded = true
        return url
    }
    static func resourceDigests(_ package: FeedbackReproduction.Package) -> [String: String] {
        let metadataEntries: Set<String> = ["document.md", "sample.md", "diagnostics.txt", "manifest.json"]
        var digests: [String: String] = [:]
        for entry in package.entries where !metadataEntries.contains(entry.name.lowercased()) {
            digests[entry.name] = FeedbackAttachmentClient.digest(entry.data)
        }
        return digests
    }
    static func packageFingerprint(_ package: FeedbackReproduction.Package) -> String {
        FeedbackAttachmentClient.digest(package.entries.reduce(into: Data()) { data, entry in
            data.append(Data(entry.name.utf8)); data.append(0); data.append(Data(FeedbackAttachmentClient.digest(entry.data).utf8))
        })
    }
    init(_ incident: ErrorIncident) { self.incident = incident }
    var report: String {
        if incident.kind == .general {
            return "Incident: \(incident.id.uuidString)\n" + notes + (includeDiagnostics ? "\n\n" + diagnosticsText : "")
        }
        return "Operation: \(incident.kind.rawValue)\nObserved result: \(incident.displayTitle)\n" + notes + (includeDiagnostics ? "\n\n" + diagnosticsText : "")
    }

    /// Complete copy/save report text matching the GitHub submission body, preserving the Incident ID
    /// and any confirmed private/public attachment reference ONLY when bound to the current reviewed
    /// package digest and visibility (H5-11, Q20-01).
    var finalReportText: String {
        let attachedPublic = effectiveUploadedAttachmentURL
        let attachedPrivate = effectiveUploadedAttachmentReference
        let privateText = attachedPrivate.flatMap { value -> String? in
            guard value.hasPrefix("FM-"), value.utf8.count == 67,
                  value.dropFirst(3).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            return "Attachment reference: \(value) (private; maintainers only)\n\n"
        } ?? ""
        let attachmentPrefix = !privateText.isEmpty
            ? privateText
            : attachedPublic.map { "[Download reproduction ZIP](\($0.absoluteString))\n\n" } ?? ""
        let header: String
        if incident.kind == .general {
            header = "Incident: \(incident.id.uuidString)\n"
        } else {
            header = "Operation: \(incident.kind.rawValue)\nObserved result: \(incident.displayTitle)\nIncident: \(incident.id.uuidString)\n"
        }
        return attachmentPrefix + header + notes + (includeDiagnostics ? "\n\n" + diagnosticsText : "")
    }
}

/// App-owned errors share collection, recovery controls and a single feedback route.
enum ErrorFeedback {
    static let store: ErrorIncidentStore = {
        guard Bundle.main.bundleIdentifier == "com.xykong.Markdown" else { return ErrorIncidentStore() }
        return ErrorIncidentStore(
            fileURL: SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("error-incidents.json"),
            asyncPersistence: true
        )
    }()
    static var materialPresenter: ((IncidentDraft) -> Void)?
    /// Q31-02 & H31-01: Resolves a live open materials window's working draft by incident UUID
    /// so duplicate handoff retries still reuse the open window even when `FeedbackMaterialWindow`
    /// keeps an isolated working copy of the incoming draft.
    static var liveMaterialDraftProvider: ((UUID) -> IncidentDraft?)?
    static var reportPrepared: ((ErrorIncident) -> Void)?
    static var showFollowUp: (() -> Void)?
    static var followRepliesEnabled: (() -> Bool)?
    static var setFollowReplies: ((Bool) -> Void)?
    static var supplementProvider: ((ErrorIncident, @escaping (ErrorIncident) -> Void) -> Void)?
    private struct PendingReportKey: Hashable {
        let incidentID: UUID
        let transport: QuickLookFeedbackTransport
    }
    private static var pending = Set<PendingReportKey>()
    /// Optional hook wired by FeedbackFollowUpController to check whether an attachment job key
    /// was explicitly deleted before startup restoration presents it (H14-18).
    static var isRestoredAttachmentStillValid: ((UUID, String) -> Bool)?
    /// Test hook invoked on `restoreIOQueue` right before reading each candidate pending job (H14-18).
    static var beforeRestoreJobReadForTesting: ((UUID) -> Void)?
    private static var windows: [UUID: IncidentReportWindow] = [:]
    private static var drafts: [UUID: IncidentDraft] = [:]
    private static var draftOrder: [UUID] = []
    /// Shared per-incident monotonic edit sequence unifying GeneralFeedbackDraftStore,
    /// FeedbackMaterialWindow, and IncidentReportWindow so newer edits across any surface win (H9-35, H9-36).
    private static var editRevisions: [UUID: UInt64] = [:]

    static func nextEditRevision(for incidentID: UUID) -> UInt64 {
        let next = (editRevisions[incidentID] ?? 0) &+ 1
        editRevisions[incidentID] = next
        return next
    }

    /// Raises the per-incident monotonic edit counter above any revision restored from disk
    /// so fresh choices in a relaunched session always outrank persisted revisions (`H25-09`).
    static func rebaseEditRevision(for incidentID: UUID, atLeast minimum: UInt64) {
        let current = editRevisions[incidentID] ?? 0
        if minimum > current {
            editRevisions[incidentID] = minimum
        }
    }

    private static func remember(_ incoming: IncidentDraft) -> (draft: IncidentDraft, materialChanged: Bool) {
        if let existing = drafts[incoming.incident.id] {
            if existing !== incoming {
                if incoming.explicitMaterialSelection || incoming.materialRevision > existing.materialRevision {
                    // Explicit new material revision replaces attachment fields and invalidates prior consent & packages.
                    // Track note edits separately from diagnostics inclusion/redaction so explicit diagnostics opt-out
                    // from the materials window is never lost just because review-panel notes are newer (H02, H9-35, H9-36).
                    existing.materialContext = incoming.materialContext
                    existing.attachmentResources = incoming.attachmentResources
                    existing.includeDocument = incoming.includeDocument
                    if incoming.textEditRevision >= existing.textEditRevision {
                        existing.notes = incoming.notes
                        existing.textEditRevision = incoming.textEditRevision
                    }
                    let diagnosticsShouldApply: Bool
                    if incoming.diagnosticsEditRevision > existing.diagnosticsEditRevision {
                        diagnosticsShouldApply = true
                    } else if incoming.diagnosticsEditRevision < existing.diagnosticsEditRevision {
                        diagnosticsShouldApply = false
                    } else if incoming.explicitDiagnosticsChoice && !incoming.includeDiagnostics {
                        // Explicit exclusion in the new handoff always wins on equal revision.
                        diagnosticsShouldApply = true
                    } else if incoming.explicitDiagnosticsChoice || !existing.explicitDiagnosticsChoice {
                        diagnosticsShouldApply = true
                    } else {
                        diagnosticsShouldApply = false
                    }
                    if diagnosticsShouldApply {
                        existing.includeDiagnostics = incoming.includeDiagnostics
                        existing.diagnosticsEditRevision = max(existing.diagnosticsEditRevision, incoming.diagnosticsEditRevision)
                        existing.explicitDiagnosticsChoice = existing.explicitDiagnosticsChoice || incoming.explicitDiagnosticsChoice
                    }
                    // Apply diagnostic content independently from the inclusion choice so Reset Diagnostics
                    // / Clear History updates propagate even when an explicit inclusion choice exists (H11-01).
                    if incoming.diagnosticsContentRevision > existing.diagnosticsContentRevision
                        || (incoming.diagnosticsContentRevision == existing.diagnosticsContentRevision && diagnosticsShouldApply) {
                        existing.customDiagnostics = incoming.customDiagnostics
                        existing.diagnosticsContentRevision = max(existing.diagnosticsContentRevision, incoming.diagnosticsContentRevision)
                    }
                    existing.materialRevision = max(existing.materialRevision &+ 1, incoming.materialRevision)
                    existing.explicitMaterialSelection = true
                    existing.restoredSourceDocumentMissing = false
                    existing.shareAttachment = false
                    existing.restoredUpload = false
                    existing.requiresDiagnosticsReview = false
                    existing.attachmentURL = nil
                    existing.attachmentFingerprint = nil
                    existing.attachmentZipSHA256 = nil
                    existing.attachmentZipVerified = false
                    existing.lastPreparedResourceDigests = [:]
                    existing.preparedAttachmentJobKey = nil
                    existing.clearUploadedReceipt()
                    return (existing, true)
                }
                // H9-33: Reviewing a replacement attachment job (different verified `preparedAttachmentJobKey`)
                // must never display stale cached job A; preserve A's prior notes separately, adopt B's
                // verified material/notes/privacy defaults, and invalidate prior consent.
                if let incomingKey = incoming.preparedAttachmentJobKey,
                   incomingKey != existing.preparedAttachmentJobKey {
                    let baseBucket = existing.displayedNotesBucketKey ?? existing.preparedAttachmentJobKey ?? "cached"
                    var priorBucket = baseBucket
                    if priorBucket == incomingKey || (existing.archivedUnrelatedJobNotes[priorBucket] != nil && existing.archivedUnrelatedJobNotes[priorBucket] != existing.notes) {
                        var suffix = 2
                        while existing.archivedUnrelatedJobNotes["\(baseBucket)#\(suffix)"] != nil || "\(baseBucket)#\(suffix)" == incomingKey {
                            suffix += 1
                        }
                        priorBucket = "\(baseBucket)#\(suffix)"
                    }
                    if !existing.notes.isEmpty && existing.notes != incoming.notes {
                        existing.archivedUnrelatedJobNotes[priorBucket] = existing.notes
                    }
                    existing.materialContext = incoming.materialContext
                    existing.attachmentResources = incoming.attachmentResources
                    existing.notes = incoming.notes
                    existing.textEditRevision = incoming.textEditRevision
                    existing.includeDiagnostics = incoming.includeDiagnostics
                    existing.customDiagnostics = incoming.customDiagnostics
                    existing.diagnosticsEditRevision = incoming.diagnosticsEditRevision
                    existing.diagnosticsContentRevision = incoming.diagnosticsContentRevision
                    existing.explicitDiagnosticsChoice = incoming.explicitDiagnosticsChoice
                    existing.requiresDiagnosticsReview = incoming.requiresDiagnosticsReview
                    existing.includeDocument = incoming.includeDocument
                    existing.shareAttachment = incoming.shareAttachment
                    existing.attachmentURL = incoming.attachmentURL
                    existing.attachmentFingerprint = incoming.attachmentFingerprint
                    existing.attachmentZipSHA256 = incoming.attachmentZipSHA256
                    existing.attachmentZipVerified = incoming.attachmentZipVerified
                    existing.lastPreparedResourceDigests = incoming.lastPreparedResourceDigests
                    existing.preparedAttachmentJobKey = incomingKey
                    existing.displayedNotesBucketKey = incomingKey
                    existing.restoredUpload = incoming.restoredUpload
                    existing.restoredSourceDocumentMissing = incoming.restoredSourceDocumentMissing
                    existing.uploadedAttachment = incoming.uploadedAttachment
                    existing.uploadedAttachmentReference = incoming.uploadedAttachmentReference
                    existing.uploadedAttachmentFingerprint = incoming.uploadedAttachmentFingerprint
                    existing.uploadedAttachmentVisibility = incoming.uploadedAttachmentVisibility
                    existing.uploadedAttachmentRevocationGeneration = incoming.uploadedAttachmentRevocationGeneration
                    existing.explicitMaterialSelection = false
                    existing.materialRevision &+= 1
                    return (existing, true)
                }
                existing.includeDiagnostics = existing.includeDiagnostics && incoming.includeDiagnostics
                if incoming.hasExplicitIncludeDocumentChoice {
                    existing.includeDocument = existing.includeDocument && incoming.includeDocument
                } else if existing.materialContext?.document == nil {
                    existing.includeDocument = incoming.includeDocument
                }
                if existing.notes.isEmpty { existing.notes = incoming.notes }
                if existing.customDiagnostics == nil { existing.customDiagnostics = incoming.customDiagnostics }
                if existing.materialContext == nil && incoming.materialContext != nil {
                    existing.materialContext = incoming.materialContext
                    existing.attachmentResources = incoming.attachmentResources
                    return (existing, true)
                }
                if existing.handoffMaterialUnavailableReason == nil, let reason = incoming.handoffMaterialUnavailableReason {
                    existing.handoffMaterialUnavailableReason = reason
                }
                if existing.handoffMaterialUnavailableNotice == nil, let notice = incoming.handoffMaterialUnavailableNotice {
                    existing.handoffMaterialUnavailableNotice = notice
                }
            }
            return (existing, false)
        }
        drafts[incoming.incident.id] = incoming; draftOrder.append(incoming.incident.id)
        while draftOrder.count > 100 {
            let oldest = draftOrder.removeFirst()
            if windows[oldest] == nil { drafts.removeValue(forKey: oldest) }
        }
        return (incoming, false)
    }
    /// Caches user-edited notes and diagnostics toggle from Review Feedback so closing an outer
    /// alert or taking a recovery action never discards edited notes (H7-17).
    static func rememberEditedDraft(_ incoming: IncidentDraft) {
        incoming.textEditRevision = max(incoming.textEditRevision, nextEditRevision(for: incoming.incident.id))
        if let existing = drafts[incoming.incident.id] {
            if existing !== incoming {
                existing.notes = incoming.notes
                existing.textEditRevision = max(existing.textEditRevision, incoming.textEditRevision)
                existing.includeDiagnostics = incoming.includeDiagnostics
                existing.explicitDiagnosticsChoice = existing.explicitDiagnosticsChoice || incoming.explicitDiagnosticsChoice
                existing.diagnosticsEditRevision = max(existing.diagnosticsEditRevision, incoming.diagnosticsEditRevision)
            }
            return
        }
        drafts[incoming.incident.id] = incoming
        draftOrder.append(incoming.incident.id)
        while draftOrder.count > 100 {
            let oldest = draftOrder.removeFirst()
            if windows[oldest] == nil { drafts.removeValue(forKey: oldest) }
        }
    }

    static func cachedDraft(for incidentID: UUID) -> IncidentDraft? {
        drafts[incidentID]
    }

    private static let restoreIOQueue = DispatchQueue(label: "com.markdownquicklook.app.feedback-restore-io", qos: .utility)

    /// Restores up to 3 un-opened pending uploads off the main thread, revalidating each job's
    /// metadata key, revision, and revocation generation after reading and on main so an attachment
    /// deleted in My Feedback while another job is hydrating is never reopened (Q7-22, H14-18).
    static func restorePendingUploads(completion: (() -> Void)? = nil) {
        let preReadHook = beforeRestoreJobReadForTesting
        restoreIOQueue.async {
            IncidentDocumentTransfer.sweepExpired()
            FeedbackAttachmentJob.pruneExpired()
            IncidentDraft.sweepTemporaryAttachments()
            let pending = FeedbackAttachmentJob.allMetadata().filter { !$0.opened }.prefix(3)
            struct RestoredItem {
                let draft: IncidentDraft
                let zipSHA256: String?
                let isLocalStaged: Bool
                let incidentID: UUID
                let expectedKey: String
                let expectedRevision: Int
                let revocationGeneration: UInt64
            }
            var hydrated: [RestoredItem] = []
            for meta in pending {
                let incidentID = meta.incident.id
                let expectedKey = meta.key
                let revGen = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incidentID)
                preReadHook?(incidentID)
                guard let liveBefore = try? FeedbackAttachmentJob.loadMetadataIfPresent(incidentID),
                      !liveBefore.opened,
                      liveBefore.key == expectedKey else {
                    continue
                }
                let draft = liveBefore.draft()
                var verifiedSHA: String? = nil
                if let jobSHA = liveBefore.zipSHA256,
                   FileManager.default.fileExists(atPath: liveBefore.zip.path),
                   (try? liveBefore.readVerifiedZIP()) != nil {
                    verifiedSHA = jobSHA
                }
                // Revalidate live metadata key, revision, opened flag, and revocation generation AFTER
                // reading sidecars/ZIP so concurrent deletion/replacement never resurrects stale state (H14-18).
                guard let liveAfter = try? FeedbackAttachmentJob.loadMetadataIfPresent(incidentID),
                      !liveAfter.opened,
                      liveAfter.key == liveBefore.key,
                      liveAfter.effectiveRevision == liveBefore.effectiveRevision,
                      FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incidentID) == revGen else {
                    continue
                }
                hydrated.append(RestoredItem(
                    draft: draft,
                    zipSHA256: verifiedSHA,
                    isLocalStaged: liveAfter.displayUploadState == .staged,
                    incidentID: incidentID,
                    expectedKey: expectedKey,
                    expectedRevision: liveAfter.effectiveRevision,
                    revocationGeneration: revGen
                ))
            }
            // Re-check every buffered item right before handing off to main so an earlier item
            // deleted, opened, or replaced while a later item was hydrating is dropped cleanly (H14-18).
            let verifiedBatch = hydrated.filter { item in
                guard FeedbackAttachmentCoordinator.currentRevocationGeneration(for: item.incidentID) == item.revocationGeneration,
                      let latest = try? FeedbackAttachmentJob.loadMetadataIfPresent(item.incidentID),
                      !latest.opened,
                      latest.key == item.expectedKey,
                      latest.effectiveRevision == item.expectedRevision else {
                    return false
                }
                return true
            }
            DispatchQueue.main.async {
                for item in verifiedBatch {
                    guard FeedbackAttachmentCoordinator.currentRevocationGeneration(for: item.incidentID) == item.revocationGeneration else {
                        continue
                    }
                    if let validator = isRestoredAttachmentStillValid, !validator(item.incidentID, item.expectedKey) {
                        continue
                    }
                    if windows[item.incidentID] != nil {
                        continue
                    }
                    if let sha = item.zipSHA256 {
                        item.draft.attachmentZipSHA256 = sha
                        item.draft.attachmentZipVerified = true
                    } else {
                        // Never present an unverified/corrupt ZIP as ready locally (Q8-08).
                        item.draft.attachmentZipVerified = false
                        item.draft.attachmentURL = nil
                        item.draft.attachmentZipSHA256 = nil
                        if item.isLocalStaged {
                            item.draft.restoredUpload = false
                            item.draft.attachmentFingerprint = nil
                        }
                    }
                    showDraft(item.draft)
                }
                completion?()
            }
        }
    }
    static let historyDidChangeNotification = Notification.Name("FluxMarkdownErrorHistoryDidChange")
    static var hasReviewableIncident: Bool {
        store.incidents.contains(where: { $0.phase == .failed || $0.phase == .timeout })
    }
    private static func notifyHistoryChanged() {
        let post = {
            NotificationCenter.default.post(name: historyDidChangeNotification, object: nil)
        }
        if Thread.isMainThread { post() } else { DispatchQueue.main.async(execute: post) }
    }
    private struct DraftClearSnapshot: Equatable {
        let textEditRevision: UInt64
        let diagnosticsEditRevision: UInt64
        let diagnosticsContentRevision: UInt64
        let materialRevision: UInt64
        let notes: String
        let includeDiagnostics: Bool
    }

    private static func captureDraftClearSnapshot() -> [UUID: DraftClearSnapshot] {
        drafts.mapValues {
            DraftClearSnapshot(
                textEditRevision: $0.textEditRevision,
                diagnosticsEditRevision: $0.diagnosticsEditRevision,
                diagnosticsContentRevision: $0.diagnosticsContentRevision,
                materialRevision: $0.materialRevision,
                notes: $0.notes,
                includeDiagnostics: $0.includeDiagnostics
            )
        }
    }

    /// Evicts ONLY closed, unchanged drafts that were eligible at Clear request time and whose
    /// incident did not survive the clear, preserving post-Clear edits and surviving incidents (Q13-02).
    private static func evictClearedDrafts(captured eligible: [UUID: DraftClearSnapshot]) {
        let survivingIncidentIDs = Set(store.incidents.map(\.id))
        drafts = drafts.filter { id, draft in
            if windows[id] != nil { return true }
            if survivingIncidentIDs.contains(id) { return true }
            guard let before = eligible[id] else { return true }
            let current = DraftClearSnapshot(
                textEditRevision: draft.textEditRevision,
                diagnosticsEditRevision: draft.diagnosticsEditRevision,
                diagnosticsContentRevision: draft.diagnosticsContentRevision,
                materialRevision: draft.materialRevision,
                notes: draft.notes,
                includeDiagnostics: draft.includeDiagnostics
            )
            return current != before
        }
        draftOrder = draftOrder.filter { drafts[$0] != nil }
    }

    @discardableResult
    static func clearHistory() -> Bool {
        let eligibleDrafts = captureDraftClearSnapshot()
        let cleared = store.clear()
        if cleared {
            evictClearedDrafts(captured: eligibleDrafts)
        }
        notifyHistoryChanged()
        return cleared
    }

    /// Asynchronously clears persisted error history without blocking the UI thread on file locks (Q12-10, Q13-02).
    static func clearHistoryAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        let eligibleDrafts = captureDraftClearSnapshot()
        store.clearAsync(timeout: timeout) { cleared in
            if cleared {
                evictClearedDrafts(captured: eligibleDrafts)
            }
            notifyHistoryChanged()
            completion(cleared)
        }
    }

    /// Returns a read-only view of the latest live parent diagnostic settings for an incident,
    /// used by an already-open materials window before packaging or handoff (H10-02).
    static var liveGeneralDraftSnapshotProvider: ((UUID) -> IncidentDraft?)?
    static func text(_ key: String) -> String { NSLocalizedString(key, comment: "Error guidance and contextual feedback") }
    enum QuickLookFeedbackTransport: Hashable {
        case directGitHub
        case hostReview
        case hostDocumentReview
        case hostMaterials
        case hostFollowUp
    }

    static var isQuickLookProcessOverrideForTesting: Bool?
    static var quickLookReportSenderForTesting: ((Data, Bool, @escaping (Bool) -> Void) -> Void)?
    static var quickLookReportOutcomeSenderForTesting: ((Data, QuickLookFeedbackTransport, @escaping (SearchLaunchOutcome) -> Void) -> Void)?
    /// Test seam overriding marker-only reply-tracking retry from Quick Look (Q24-12).
    static var quickLookTrackingRetrySenderForTesting: ((Data, @escaping (SearchLaunchOutcome) -> Void) -> Void)?
    /// Test-injectable deadline for off-main reply-tracking preference lookup in Quick Look (Q26-06).
    static var quickLookPreferenceTimeoutForTesting: TimeInterval?
    private static var pendingTrackingRetries: Set<UUID> = []
    /// Distinguishes why a Quick Look feedback request cannot fit inside the XPC handoff envelope (Q29-21, Q29-27).
    enum QuickLookPayloadLimitViolation: Equatable {
        case notesExceeded
        case combinedPayloadExceeded
        case invalidTransferMetadata
    }

    /// Checks whether a Quick Look direct/review/materials feedback request exceeds the XPC transport
    /// limits (8,000 UTF-8 note bytes or 16,384 encoded request bytes—INCLUDING a placeholder
    /// `transferToken` UUID for document transfers matching `IncidentFeedbackHandoff.persist`) BEFORE
    /// dispatching without performing synchronous disk I/O on the main thread (Q25-11, Q26-06, Q26-10, Q29-21, Q29-27).
    static func quickLookFeedbackRequestLimitViolation(
        _ draft: IncidentDraft,
        review: Bool = false,
        materialReview: Bool = false
    ) -> QuickLookPayloadLimitViolation? {
        if draft.notes.utf8.count > 8000 { return .notesExceeded }
        var request = IncidentFeedbackRequest(
            incident: draft.incident,
            includeDiagnostics: draft.includeDiagnostics,
            notes: draft.notes
        )
        request.review = review
        let hasDocumentTransfer = review && !materialReview && draft.includeDocument && draft.materialContext?.document != nil
        request.includeDocument = (review && !materialReview) ? draft.includeDocument : nil
        if materialReview {
            request.materialReview = true
            request.sample = draft.materialContext?.sample
            if request.sample == nil && draft.handoffMaterialUnavailableReason == "excerptExpired" {
                request.materialUnavailableReason = "excerptExpired"
            }
            if let ctx = draft.materialContext {
                request.sourceFormat = ctx.sourceFormat
                request.windowScope = ctx.windowScope
                request.startLineOffset = ctx.startLineOffset
                request.startLineUnknown = ctx.startLineUnknown
            }
        } else if review && !hasDocumentTransfer && draft.handoffMaterialUnavailableReason == "excerptExpired" {
            request.materialUnavailableReason = "excerptExpired"
        }
        request.operationID = UUID()
        if hasDocumentTransfer {
            // Q29-21: Account for the exact `transferToken` UUID added by SearchLauncher before
            // `IncidentFeedbackHandoff.persist` validates the 16,384-byte request envelope.
            request.transferToken = UUID()
        }
        if !review && !materialReview {
            let cachedTrack: Bool
            if let hostHook = followRepliesEnabled {
                cachedTrack = hostHook()
            } else {
                switch preferenceProvider().cachedFeedbackFollowRepliesPreference {
                case .explicit(let value): cachedTrack = value
                case .verifiedMissing: cachedTrack = true
                case .unavailable: cachedTrack = false
                }
            }
            request.trackReplies = cachedTrack
        }
        guard let data = try? JSONEncoder().encode(request),
              data.count <= 16384,
              IncidentFeedbackRequest.decode(data) != nil else {
            // Q25-11, Q29-21, Q29-27 & Q31-09: Only report `.combinedPayloadExceeded` when a
            // non-mutating check confirms that removing the captured `sample` actually makes the
            // encoded request fit; when notes/metadata alone exceed 16 KB (including `.hostDocumentReview`
            // where `sample` lives in `IncidentDocumentTransfer` rather than `request`), keep the
            // excerpt intact and report `.notesExceeded`.
            if materialReview && request.sample != nil {
                var sampleFree = request
                sampleFree.sample = nil
                if let trimmed = try? JSONEncoder().encode(sampleFree),
                   trimmed.count <= 16384,
                   IncidentFeedbackRequest.decode(trimmed) != nil {
                    return .combinedPayloadExceeded
                }
            }
            return .notesExceeded
        }
        return nil
    }

    /// Non-mutating check confirming whether clearing `draft.materialContext?.sample` would allow
    /// the Quick Look handoff for `transport` to fit within XPC/envelope bounds (Q31-09).
    static func canResolvePayloadOverflowByDroppingSample(
        _ draft: IncidentDraft,
        transport: QuickLookFeedbackTransport
    ) -> Bool {
        guard let ctx = draft.materialContext, ctx.sample != nil else { return false }
        guard draft.notes.utf8.count <= 8000 else { return false }
        switch transport {
        case .hostMaterials:
            var request = IncidentFeedbackRequest(
                incident: draft.incident,
                includeDiagnostics: draft.includeDiagnostics,
                notes: draft.notes
            )
            request.materialReview = true
            request.sample = nil
            request.sourceFormat = ctx.sourceFormat
            request.windowScope = ctx.windowScope
            request.startLineOffset = ctx.startLineOffset
            request.startLineUnknown = ctx.startLineUnknown
            request.operationID = UUID()
            guard let data = try? JSONEncoder().encode(request),
                  data.count <= 16384,
                  IncidentFeedbackRequest.decode(data) != nil else { return false }
            return true
        case .hostDocumentReview:
            guard draft.includeDocument, let document = ctx.document else { return false }
            var request = IncidentFeedbackRequest(
                incident: draft.incident,
                includeDiagnostics: draft.includeDiagnostics,
                notes: draft.notes
            )
            request.review = true
            request.includeDocument = draft.includeDocument
            request.operationID = UUID()
            var brokerPreview = request
            brokerPreview.transferToken = UUID()
            guard let previewBytes = try? JSONEncoder().encode(brokerPreview),
                  previewBytes.count <= 16384,
                  IncidentFeedbackRequest.decode(previewBytes) != nil else { return false }
            let transferWithoutSample = IncidentDocumentTransfer(
                request: request,
                document: document,
                sample: nil,
                displayName: IncidentDocumentTransfer.sanitizedDisplayName(draft.documentName, format: ctx.sourceFormat),
                sourceFormat: ctx.sourceFormat,
                windowScope: ctx.windowScope,
                startLineOffset: ctx.startLineOffset,
                startLineUnknown: ctx.startLineUnknown
            )
            guard let transferBytes = try? JSONEncoder().encode(transferWithoutSample),
                  IncidentDocumentTransfer.decode(transferBytes) != nil else { return false }
            return true
        case .directGitHub, .hostReview, .hostFollowUp:
            return false
        }
    }

    static func quickLookFeedbackRequestExceedsLimit(
        _ draft: IncidentDraft,
        review: Bool = false,
        materialReview: Bool = false
    ) -> Bool {
        quickLookFeedbackRequestLimitViolation(draft, review: review, materialReview: materialReview) != nil
    }

    static var isQuickLookProcess: Bool {
        isQuickLookProcessOverrideForTesting ?? (Bundle.main.bundleIdentifier == "com.xykong.Markdown.QuickLook")
    }
    /// Q32-08 & H32-08: Derive GitHub submission disclosure directly from the live diagnostics
    /// inclusion flag so opting out never displays "includes system information".
    static func githubSubmissionDisclosure(includeDiagnostics: Bool) -> String {
        if includeDiagnostics {
            return text("Opens GitHub with this error and system information. You confirm publication there.")
        }
        return text("Opens GitHub with this error without system information. You confirm publication there.")
    }

    static func alertDisclosure(includeDiagnostics: Bool) -> String {
        let base = githubSubmissionDisclosure(includeDiagnostics: includeDiagnostics)
        if isQuickLookProcess {
            return base
        }
        return base + " " + text("FluxMarkdown can check this public Issue for replies while running. Manage reminders in My Feedback.")
    }

    static var reportActionHelp: String {
        githubSubmissionDisclosure(includeDiagnostics: true)
    }
    static func reviewActionHelp(hasCapturedDocument: Bool) -> String {
        if isQuickLookProcess {
            if hasCapturedDocument {
                return text("Opens FluxMarkdown to review this error, system information, and the captured preview locally before you confirm on GitHub.")
            }
            return text("Opens FluxMarkdown to review this error and system information before you confirm on GitHub.")
        }
        // Q35-11: In the host app, Review Feedback opens a local IncidentReportWindow to inspect
        // or exclude diagnostics before proceeding to GitHub rather than launching GitHub directly.
        if hasCapturedDocument {
            return text("Opens the feedback window to review or exclude diagnostics and inspect the captured document locally before you confirm on GitHub.")
        }
        return text("Opens the feedback window to review or exclude diagnostics locally before you confirm on GitHub.")
    }
    static var reviewActionHelp: String {
        reviewActionHelp(hasCapturedDocument: false)
    }
    static var disclosure: String {
        if isQuickLookProcess {
            return text("Opens FluxMarkdown to review this error and system information before you confirm on GitHub.")
        }
        return text("Opens GitHub with this error and system information. You confirm publication there.") + " " + text("FluxMarkdown can check this public Issue for replies while running. Manage reminders in My Feedback.")
    }

    /// Test-injectable preference provider so error-capture tests never touch live user preferences (P2-03).
    static var preferenceProvider: () -> AppearancePreference = { .shared }
    static var probeDefaultsProvider: () -> UserDefaults = { .standard }
    /// Test-injectable update diagnostics provider so update tests never touch UserDefaults.standard (P1-02).
    static var updateDiagnosticsProvider: () -> UpdateDiagnostics = { .shared }

    /// Computes a canonical sanitized signature of the effective diagnostic settings & language
    /// preference that `capture` will freeze for `(kind, settingsOverrides)` so repeated native
    /// failures with changed settings never collapse onto an earlier attempt's incident (Q14-13).
    /// Pass `useCachedPreferences: true` on the main thread to avoid blocking on disk `stat`/reads (Q24-06).
    static func effectiveDiagnosticDeduplicationSignature(
        for kind: FailureKind,
        settingsOverrides: [String: Any],
        useCachedPreferences: Bool = false
    ) -> String {
        let preferences = preferenceProvider()
        var rawSettings = useCachedPreferences ? preferences.cachedDiagnosticSettings : preferences.diagnosticSettings
        for (key, value) in settingsOverrides {
            rawSettings[key] = value
        }
        let allSettings = DiagnosticSettings.sanitize(rawSettings)
        let settings = [.attribution, .update, .browser, .link, .fileRead, .fileSave, .fileTooLarge].contains(kind)
            ? allSettings.filter { $0.key == "uiLanguage" } : allSettings
        let uiLanguage = useCachedPreferences ? preferences.cachedUILanguage : preferences.uiLanguage
        let lang = DiagnosticEnvironment.current(languagePreference: uiLanguage)["languagePreference"] ?? "unknown"
        let pairs = settings.keys.sorted().map { "\($0)=\(settings[$0] ?? "")" }.joined(separator: ",")
        return "lang=\(lang);\(pairs)"
    }

    @discardableResult static func capture(_ kind: FailureKind, error: Error? = nil,
                                          phase: IncidentPhase = .failed, scope: UUID? = nil, reason: IncidentReason? = nil, recoveryAction: RendererRecoveryAction? = nil, targetVersion: String? = nil, renderingBlocker: FailureKind? = nil, stage: String? = nil, settingsOverrides: [String: Any] = [:], useCachedPreferences: Bool = false) -> ErrorIncident {
        let source: IncidentSource = Bundle.main.bundleIdentifier == "com.xykong.Markdown.QuickLook" ? .quicklook : .app
        // Resolve injected preferences BEFORE capturing environment so isolated tests never read AppearancePreference.shared (B5-35).
        // When `useCachedPreferences` is set (e.g. main-actor render transitions), read the validated
        // in-memory snapshot without touching disk so a stalled home directory cannot freeze the UI (Q24-06).
        let preferences = preferenceProvider()
        let uiLanguage = useCachedPreferences ? preferences.cachedUILanguage : preferences.uiLanguage
        var environment = DiagnosticEnvironment.current(languagePreference: uiLanguage)
        if let targetVersion { environment["targetVersion"] = targetVersion }
        var rawSettings = useCachedPreferences ? preferences.cachedDiagnosticSettings : preferences.diagnosticSettings
        for (key, value) in settingsOverrides {
            rawSettings[key] = value
        }
        let allSettings = DiagnosticSettings.sanitize(rawSettings)
        let settings = [.attribution, .update, .browser, .link, .fileRead, .fileSave, .fileTooLarge].contains(kind)
            ? allSettings.filter { $0.key == "uiLanguage" } : allSettings
        var incident = ErrorIncident(kind: kind, source: source, phase: phase, scope: scope, error: error,
                                     environment: environment, settings: settings, stage: stage)
        if kind == .update, let error {
            incident.updateSession = updateDiagnosticsProvider().freeze(error: error)
        }
        incident.reason = reason
        incident.recoveryAction = recoveryAction
        incident.renderingBlocker = renderingBlocker
        incident.historyUnavailable = store.unavailable
        let contextKeys = Set(incident.settings.keys)
        incident.settingChanges = preferences.history?.snapshot().events.filter { contextKeys.contains($0.key) }.suffix(5).compactMap {
            let change = IncidentSettingChange(key: $0.key, before: $0.oldValue, after: $0.newValue, date: $0.date)
            return change.isValid ? change : nil
        } ?? []
        if source == .app, [.quickLook, .images, .previewLimit, .previewLimitBeyondApp].contains(kind) {
            let result = probeDefaultsProvider().string(forKey: "quickLookLastProbeResult") ?? "not-run"
            incident.previewTest = ErrorIncident.allowedProbeOutcomes.contains(result) ? result : "not-run"
        }
        if let scope {
            incident.steps = store.incidents.filter { $0.scope == scope }.suffix(12).map { IncidentStep(kind: $0.kind, phase: $0.phase, date: $0.date) }
        }
        store.record(incident)
        if store.unavailable { incident.historyUnavailable = true }
        notifyHistoryChanged()
        os_log("Incident %{public}@ %{public}@ %{public}@", log: OSLog(subsystem: "com.markdownquicklook.app", category: "ErrorFeedback"),
               type: phase == .failed ? .error : .info, incident.id.uuidString, kind.rawValue, phase.rawValue)
        return incident
    }

    /// QS-04: Invalidates cached uploaded attachment receipts on confirmed deletion even when no
    /// report window is currently open for `incidentID`, so a subsequent direct notice report
    /// never exports a link or reference to a deleted attachment.
    static func invalidateAttachmentReceipt(for incidentID: UUID, deletedKey: String) {
        let apply = {
            guard let cached = drafts[incidentID] else { return }
            if cached.preparedAttachmentJobKey == nil || cached.preparedAttachmentJobKey == deletedKey {
                cached.clearUploadedReceipt()
                cached.attachmentURL = nil
                cached.attachmentZipSHA256 = nil
                cached.attachmentZipVerified = false
                cached.preparedAttachmentJobKey = nil
                cached.restoredUpload = false
                cached.restoredSourceDocumentMissing = false
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private struct FrozenBrowserLaunchPayload {
        let incident: ErrorIncident
        let includeDiagnostics: Bool
        let notes: String
        let customDiagnostics: String?
        let attachedPublic: URL?
        let attachedPrivate: String?
        let preparedJobKey: String?

        init(from draft: IncidentDraft) {
            self.incident = draft.incident
            self.includeDiagnostics = draft.includeDiagnostics
            self.notes = draft.notes
            self.customDiagnostics = draft.customDiagnostics
            // QS-04: Honor effective receipt eligibility (including revocation generation) before
            // freezing a browser launch URL so deleted attachments are never exported.
            self.attachedPublic = draft.effectiveUploadedAttachmentURL
            self.attachedPrivate = draft.effectiveUploadedAttachmentReference
            self.preparedJobKey = (self.attachedPublic != nil || self.attachedPrivate != nil)
                ? draft.preparedAttachmentJobKey
                : nil
        }

        func makeFallbackDraft() -> IncidentDraft {
            let d = IncidentDraft(incident)
            d.includeDiagnostics = includeDiagnostics
            d.restoreNotes(notes)
            d.customDiagnostics = customDiagnostics
            if attachedPublic != nil {
                d.includeDocument = true
                d.shareAttachment = true
                d.uploadedAttachment = attachedPublic
            } else if attachedPrivate != nil {
                d.includeDocument = true
                d.shareAttachment = false
                d.uploadedAttachmentReference = attachedPrivate
            }
            d.preparedAttachmentJobKey = preparedJobKey
            return d
        }
    }

    /// Test override for default browser handoffs in `report(...)` so XCTest runs never launch real browser tabs (B15-09).
    static var defaultOpenURLForTesting: ((URL) -> Bool)?

    /// Retries ONLY reply-tracking marker persistence for an incident whose GitHub issue form
    /// already opened, guaranteeing no second browser tab is ever launched even after broker
    /// restart or coordinator TTL expiry (Q24-12).
    static func retryReplyTracking(
        _ incomingDraft: IncidentDraft,
        onTrackingPending: ((IncidentDraft) -> Void)? = nil,
        onConfirmed: ((IncidentDraft) -> Void)? = nil
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                retryReplyTracking(incomingDraft, onTrackingPending: onTrackingPending, onConfirmed: onConfirmed)
            }
            return
        }
        let (draft, _) = remember(incomingDraft)
        let incidentID = draft.incident.id
        guard pendingTrackingRetries.insert(incidentID).inserted else { return }
        let registration = PendingDirectFeedbackRegistration(
            incidentID: incidentID,
            date: draft.incident.date,
            createdAt: Date()
        )
        guard let data = try? JSONEncoder().encode(registration),
              PendingDirectFeedbackRegistration.decode(data) != nil else {
            pendingTrackingRetries.remove(incidentID)
            onTrackingPending?(draft)
            return
        }
        let finish: (SearchLaunchOutcome) -> Void = { outcome in
            let deliver = {
                pendingTrackingRetries.remove(incidentID)
                if outcome == .confirmed {
                    // Q33-11: Use tracking-only `failed: nil` so a late reply-tracking result
                    // never clears an active newer `.hostFollowUp` ("Open My Feedback") failure.
                    windows[incidentID]?.updateStatus(failed: nil, trackingPending: false)
                    onConfirmed?(draft)
                } else {
                    if let window = windows[incidentID] {
                        window.updateStatus(failed: nil, trackingPending: true)
                    } else {
                        onTrackingPending?(draft)
                    }
                }
            }
            if Thread.isMainThread { deliver() } else { DispatchQueue.main.async(execute: deliver) }
        }
        if isQuickLookProcess {
            if let sender = quickLookTrackingRetrySenderForTesting {
                sender(data, finish)
            } else {
                SearchLaunchClient.registerFeedbackTracking(data, completion: finish)
            }
        } else {
            DirectFeedbackIssueLauncher.shared.registerTrackingOnlyWithStatus(registrationData: data) { status in
                switch status {
                case .confirmed:
                    finish(.confirmed)
                case .confirmedTrackingPending:
                    finish(.confirmedTrackingPending)
                case .unconfirmed:
                    finish(.unconfirmedTimeout)
                case .failed:
                    finish(.failed)
                }
            }
        }
    }

    static func report(_ requestDraft: IncidentDraft, review: Bool = false, failure: ((IncidentDraft) -> Void)? = nil, onDeliveryFailure: ((IncidentDraft, Bool) -> Void)? = nil, onDeliveryFailureHandled: ((IncidentDraft, Bool) -> Bool)? = nil, onTrackingPending: ((IncidentDraft) -> Void)? = nil, onConfirmed: ((IncidentDraft) -> Void)? = nil, openURL: ((URL) -> Bool)? = nil, collectSupplement: Bool = true, bringForward: Bool = true, forceInvalidateConsent: Bool = false) {
        let resolvedOpenURL: (URL) -> Bool = openURL ?? defaultOpenURLForTesting ?? { url in
            if FeedbackPanelStyle.isRunningUnderXCTest { return false }
            return NSWorkspace.shared.open(url)
        }
        reportInternal(
            requestDraft,
            review: review,
            failure: failure,
            onDeliveryFailure: onDeliveryFailure,
            onDeliveryFailureHandled: onDeliveryFailureHandled,
            onTrackingPending: onTrackingPending,
            onConfirmed: onConfirmed,
            openURL: resolvedOpenURL,
            collectSupplement: collectSupplement,
            bringForward: bringForward,
            forceInvalidateConsent: forceInvalidateConsent,
            frozenLaunchPayload: nil
        )
    }

    private static func reportInternal(_ requestDraft: IncidentDraft, review: Bool, failure: ((IncidentDraft) -> Void)?, onDeliveryFailure: ((IncidentDraft, Bool) -> Void)?, onDeliveryFailureHandled: ((IncidentDraft, Bool) -> Bool)?, onTrackingPending: ((IncidentDraft) -> Void)?, onConfirmed: ((IncidentDraft) -> Void)?, openURL: @escaping (URL) -> Bool, collectSupplement: Bool, bringForward: Bool, forceInvalidateConsent: Bool, frozenLaunchPayload: FrozenBrowserLaunchPayload?) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                reportInternal(requestDraft, review: review, failure: failure, onDeliveryFailure: onDeliveryFailure, onDeliveryFailureHandled: onDeliveryFailureHandled, onTrackingPending: onTrackingPending, onConfirmed: onConfirmed, openURL: openURL, collectSupplement: collectSupplement, bringForward: bringForward, forceInvalidateConsent: forceInvalidateConsent, frozenLaunchPayload: frozenLaunchPayload)
            }
            return
        }
        let notifyFailure: (IncidentDraft, Bool) -> Void = { failedDraft, unconfirmed in
            if let onDeliveryFailureHandled {
                if !onDeliveryFailureHandled(failedDraft, unconfirmed) {
                    // Originating surface disappeared or was superseded: route to the live replacement
                    // window for the same incident (in BOTH Host and Quick Look, preserving newer edits
                    // and any existing handoff recovery), or reopen in Host if no replacement exists (H14-16, H30-09, Q31-11).
                    if let liveReplacement = windows[failedDraft.incident.id] {
                        liveReplacement.updateStatus(failed: true, unconfirmed: unconfirmed)
                    } else if !isQuickLookProcess {
                        showDraft(failedDraft, failed: true, unconfirmed: unconfirmed)
                    }
                }
            } else if let onDeliveryFailure {
                onDeliveryFailure(failedDraft, unconfirmed)
            } else if let failure {
                failure(failedDraft)
            } else if let liveReplacement = windows[failedDraft.incident.id] {
                liveReplacement.updateStatus(failed: true, unconfirmed: unconfirmed)
            } else if !isQuickLookProcess {
                showDraft(failedDraft, failed: true, unconfirmed: unconfirmed)
            }
        }

        // Host-side explicit review (`review: true`) must NEVER be suppressed by an in-flight or
        // recently completed browser launch for the same incident, and must apply material updates
        // cleanly through `remember` + consent invalidation without mutating a frozen browser launch (H14-17).
        if !isQuickLookProcess && review {
            let (draft, rememberedChanged) = remember(requestDraft)
            let materialChanged = forceInvalidateConsent || rememberedChanged
            if collectSupplement, draft.includeDiagnostics, draft.incident.quickLookCheck == nil,
               draft.incident.historyUnavailable != true,
               [.quickLook, .images, .previewLimit, .previewLimitBeyondApp, .fileRead].contains(draft.incident.kind),
               let provider = supplementProvider {
                var finished = false
                let finish: (ErrorIncident) -> Void = { incident in
                    guard !finished else { return }; finished = true
                    if incident.id == draft.incident.id && incident.isValid { draft.incident = incident }
                    store.record(draft.incident)
                    showDraft(draft, bringForward: bringForward, forceInvalidateConsent: materialChanged)
                }
                provider(draft.incident) { incident in DispatchQueue.main.async { finish(incident) } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    guard !finished else { return }
                    var partial = draft.incident; partial.historyUnavailable = true
                    finish(partial)
                }
                return
            }
            store.record(draft.incident)
            showDraft(draft, bringForward: bringForward, forceInvalidateConsent: materialChanged)
            return
        }

        // Freeze the first action's safe browser payload BEFORE async supplement collection so an
        // intervening explicit material review cannot alter the in-flight browser prefill (H14-17).
        let effectivePayload: FrozenBrowserLaunchPayload?
        let draft: IncidentDraft
        let materialChanged: Bool
        if let frozenLaunchPayload {
            effectivePayload = frozenLaunchPayload
            draft = requestDraft
            materialChanged = forceInvalidateConsent
        } else {
            let remembered = remember(requestDraft)
            draft = remembered.draft
            materialChanged = forceInvalidateConsent || remembered.materialChanged
            effectivePayload = isQuickLookProcess ? nil : FrozenBrowserLaunchPayload(from: draft)
        }
        let pendingTransport: QuickLookFeedbackTransport
        if isQuickLookProcess {
            let hasDoc = review && draft.includeDocument && draft.materialContext?.document != nil
            pendingTransport = !review ? .directGitHub : (hasDoc ? .hostDocumentReview : .hostReview)
        } else {
            pendingTransport = .directGitHub
        }
        let pendingKey = PendingReportKey(incidentID: draft.incident.id, transport: pendingTransport)
        guard pending.count < 100 else { notifyFailure(effectivePayload?.makeFallbackDraft() ?? draft, false); return }
        guard pending.insert(pendingKey).inserted else { return }
        if collectSupplement, (effectivePayload?.includeDiagnostics ?? draft.includeDiagnostics),
           (effectivePayload?.incident.quickLookCheck ?? draft.incident.quickLookCheck) == nil,
           (effectivePayload?.incident.historyUnavailable ?? draft.incident.historyUnavailable) != true,
           [.quickLook, .images, .previewLimit, .previewLimitBeyondApp, .fileRead].contains(draft.incident.kind),
           let provider = supplementProvider, Bundle.main.bundleIdentifier != "com.xykong.Markdown.QuickLook" {
            let capturedPayload = effectivePayload ?? FrozenBrowserLaunchPayload(from: draft)
            var finished = false
            let finish: (ErrorIncident) -> Void = { incident in
                guard !finished else { return }; finished = true
                let enrichedIncident = (incident.id == capturedPayload.incident.id && incident.isValid) ? incident : capturedPayload.incident
                if enrichedIncident.id == draft.incident.id && enrichedIncident.isValid {
                    draft.incident = enrichedIncident
                }
                let enrichedPayload = FrozenBrowserLaunchPayload(
                    from: {
                        let tmp = capturedPayload.makeFallbackDraft()
                        tmp.incident = enrichedIncident
                        return tmp
                    }()
                )
                pending.remove(pendingKey)
                reportInternal(
                    draft,
                    review: false,
                    failure: failure,
                    onDeliveryFailure: onDeliveryFailure,
                    onDeliveryFailureHandled: onDeliveryFailureHandled,
                    onTrackingPending: onTrackingPending,
                    onConfirmed: onConfirmed,
                    openURL: openURL,
                    collectSupplement: false,
                    bringForward: bringForward,
                    forceInvalidateConsent: materialChanged,
                    frozenLaunchPayload: enrichedPayload
                )
            }
            provider(capturedPayload.incident) { incident in DispatchQueue.main.async { finish(incident) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard !finished else { return }
                var partial = capturedPayload.incident; partial.historyUnavailable = true
                finish(partial)
            }
            return
        }
        store.record(effectivePayload?.incident ?? draft.incident)
        if isQuickLookProcess {
            // Q33-10: Initialize default summary notes consistently BEFORE deriving the first
            // Quick Look operation key so continuing into "Attach Reproduction Materials" (which
            // also calls `prepareDefaultContent()`) cannot mutate `notes` mid-retry and split an
            // unconfirmed GitHub retry onto a second operation UUID.
            draft.prepareDefaultContent()
            // Preserve complete user notes through Quick Look handoff whenever within the
            // 8,000-byte notes and 16,384-byte envelope limits; apply URL prefill shortening
            // only when building the browser URL in the host app or broker (Q13-05, Q14-06, Q14-17).
            let hasDocumentForReview = review && draft.includeDocument && draft.materialContext?.document != nil
            let transport: QuickLookFeedbackTransport = !review
                ? .directGitHub
                : (hasDocumentForReview ? .hostDocumentReview : .hostReview)
            let capturedIncident = draft.incident
            let capturedIncludeDiagnostics = draft.includeDiagnostics
            let capturedIncludeDocument = draft.includeDocument
            let capturedNotes = draft.notes
            let capturedMaterialRevision = draft.materialRevision
            let capturedMaterialContext = draft.materialContext
            let capturedDocumentName = draft.documentName
            let opKey = IncidentDraft.QuickLookOperationKey(
                transport: transport,
                includeDiagnostics: capturedIncludeDiagnostics,
                includeDocument: hasDocumentForReview,
                materialRevision: capturedMaterialRevision,
                notes: capturedNotes,
                sample: nil,
                sourceFormat: nil,
                windowScope: nil,
                startLineOffset: nil,
                startLineUnknown: nil
            )
            let operationID = draft.quickLookOperationID(for: opKey)

            // Keep the Quick Look transport honest: `directGitHub` cannot carry uploaded attachment
            // receipts or host-only attachment workflows (Q22-40).
            if transport == .directGitHub && (draft.uploadedAttachment != nil || draft.uploadedAttachmentReference != nil) {
                pending.remove(pendingKey)
                draft.clearQuickLookOperationID(for: opKey)
                notifyFailure(draft, false)
                return
            }

            let browserAttemptToken = nextHostHandoffAttemptToken()
            let finishOutcome: (SearchLaunchOutcome) -> Void = { outcome in
                pending.remove(pendingKey)
                switch outcome {
                case .confirmed:
                    draft.clearQuickLookOperationID(for: opKey)
                    // Q34-08 & Q35-03: Apply browser-launch confirmation ONLY for direct GitHub
                    // launch (`!review`), never for a host Review Feedback handoff, so opening
                    // Review Feedback never clears an unrelated launch failure or tracking-pending retry.
                    // Explicit callers that provide `onConfirmed` (e.g., review handoff confirmation)
                    // still receive their callback (Q32-07); IncidentNotice.review() passes `nil`.
                    if !review {
                        windows[draft.incident.id]?.updateBrowserLaunchOutcome(
                            failed: false,
                            trackingPending: false,
                            attemptToken: browserAttemptToken
                        )
                    }
                    onConfirmed?(draft)
                case .confirmedTrackingPending:
                    // Q32-05: Browser launch is already confirmed; retire the direct-open operationID
                    // immediately so a later explicit Report opens a new tab instead of hitting the
                    // broker's 300s success cache (tracking retry uses `registerReplyTrackingOnly`, Q24-12).
                    draft.clearQuickLookOperationID(for: opKey)
                    if let window = windows[draft.incident.id] {
                        window.updateBrowserLaunchOutcome(
                            failed: false,
                            trackingPending: true,
                            attemptToken: browserAttemptToken
                        )
                    } else {
                        onTrackingPending?(draft)
                    }
                case .failed:
                    draft.clearQuickLookOperationID(for: opKey)
                    notifyFailure(draft, false)
                case .unconfirmedTimeout:
                    // Keep the retry-stable operationID intact so retrying coalesces with the
                    // delayed broker launch instead of opening duplicate editors (Q14-06).
                    notifyFailure(draft, true)
                }
            }

            let dispatchPreparedQuickLookRequest: (Bool?) -> Void = { resolvedTrackReplies in
                var request = IncidentFeedbackRequest(
                    incident: capturedIncident,
                    includeDiagnostics: capturedIncludeDiagnostics,
                    notes: capturedNotes
                )
                request.review = review
                request.includeDocument = review ? capturedIncludeDocument : nil
                request.operationID = operationID
                if review && !hasDocumentForReview && draft.handoffMaterialUnavailableReason == "excerptExpired" {
                    request.materialUnavailableReason = "excerptExpired"
                }
                if transport == .directGitHub {
                    request.trackReplies = resolvedTrackReplies ?? false
                }

                if hasDocumentForReview, let document = capturedMaterialContext?.document {
                    // Q29-21: Validate the FINAL broker metadata shape WITH a placeholder `transferToken`
                    // BEFORE dispatching over XPC so SearchLauncher never persists a transfer and then
                    // rejects it past 16,384 bytes when attaching `transferToken`.
                    var brokerEnvelopePreview = request
                    brokerEnvelopePreview.transferToken = UUID()
                    let brokerRequestFits: Bool = {
                        guard let previewBytes = try? JSONEncoder().encode(brokerEnvelopePreview) else { return false }
                        return previewBytes.count <= 16384 && IncidentFeedbackRequest.decode(previewBytes) != nil
                    }()
                    let safeDisplayName = IncidentDocumentTransfer.sanitizedDisplayName(
                        capturedDocumentName,
                        format: capturedMaterialContext?.sourceFormat
                    )
                    let transfer = IncidentDocumentTransfer(
                        request: request,
                        document: document,
                        sample: capturedMaterialContext?.sample,
                        displayName: safeDisplayName,
                        sourceFormat: capturedMaterialContext?.sourceFormat,
                        windowScope: capturedMaterialContext?.windowScope,
                        startLineOffset: capturedMaterialContext?.startLineOffset,
                        startLineUnknown: capturedMaterialContext?.startLineUnknown
                    )
                    guard brokerRequestFits,
                          let data = try? JSONEncoder().encode(transfer),
                          IncidentDocumentTransfer.decode(data) != nil else {
                        pending.remove(pendingKey)
                        draft.clearQuickLookOperationID(for: opKey)
                        // Q31-09 & Q32-07: Distinguish metadata-envelope overflow, sample-resolvable
                        // transfer overflow, and non-note transfer metadata failures so an empty
                        // description is never blamed as >8,000 bytes.
                        let violation: QuickLookPayloadLimitViolation
                        if !brokerRequestFits {
                            violation = .notesExceeded
                        } else if canResolvePayloadOverflowByDroppingSample(draft, transport: .hostDocumentReview) {
                            violation = .combinedPayloadExceeded
                        } else if capturedNotes.utf8.count > 8000 {
                            violation = .notesExceeded
                        } else {
                            violation = .invalidTransferMetadata
                        }
                        showDraft(
                            draft,
                            failed: false,
                            payloadLimitError: (transport: .hostDocumentReview, violation: violation)
                        )
                        return
                    }
                    if let outcomeSender = quickLookReportOutcomeSenderForTesting {
                        outcomeSender(data, .hostDocumentReview, finishOutcome)
                    } else if let sender = quickLookReportSenderForTesting {
                        sender(data, true) { finishOutcome($0 ? .confirmed : .failed) }
                    } else {
                        SearchLaunchClient.reportDocumentErrorWithOutcome(data, completion: finishOutcome)
                    }
                    return
                }

                guard let data = try? JSONEncoder().encode(request), IncidentFeedbackRequest.decode(data) != nil else {
                    pending.remove(pendingKey)
                    draft.clearQuickLookOperationID(for: opKey)
                    notifyFailure(draft, false)
                    return
                }
                if let outcomeSender = quickLookReportOutcomeSenderForTesting {
                    outcomeSender(data, transport, finishOutcome)
                } else if let sender = quickLookReportSenderForTesting {
                    sender(data, false) { finishOutcome($0 ? .confirmed : .failed) }
                } else if transport == .directGitHub {
                    SearchLaunchClient.openPrefilledFeedbackIssue(data, completion: finishOutcome)
                } else {
                    SearchLaunchClient.reportErrorWithOutcome(data, completion: finishOutcome)
                }
            }

            if transport == .directGitHub {
                // Resolve reply-tracking preference off the main thread under a bounded deadline so
                // an unresponsive home volume never stalls Quick Look before XPC dispatch, and an
                // unreadable or timed-out preference defaults to false (preserving opt-out) (Q26-06, Q26-09).
                if let hostHook = followRepliesEnabled {
                    dispatchPreparedQuickLookRequest(hostHook())
                } else {
                    var dispatchedOnce = false
                    let timeout = quickLookPreferenceTimeoutForTesting ?? 1.0
                    preferenceProvider().resolveFeedbackFollowRepliesEnabledAsync(timeout: timeout) { trackReplies in
                        guard !dispatchedOnce else { return }
                        dispatchedOnce = true
                        dispatchPreparedQuickLookRequest(trackReplies)
                    }
                }
                return
            }

            dispatchPreparedQuickLookRequest(nil)
        } else {
            let launchPayload = effectivePayload ?? FrozenBrowserLaunchPayload(from: draft)
            let opened = openURL(launchPayload.incident.feedbackURL(
                includeDiagnostics: launchPayload.includeDiagnostics,
                notes: launchPayload.notes,
                attachment: launchPayload.attachedPublic,
                attachmentReference: launchPayload.attachedPrivate,
                customDiagnostics: launchPayload.customDiagnostics
            ))
            // Keep the same draft reachable even if the browser later fails to load/sign in.
            // Release the in-flight entry BEFORE invoking a definite failure callback so an
            // immediate retry is never discarded; keep the 1s debounce strictly for confirmed launches (Q22-39).
            if !opened {
                pending.remove(pendingKey)
                notifyFailure(draft, false)
            } else {
                // Register for follow-up Issue discovery only after the browser handoff actually succeeded.
                reportPrepared?(launchPayload.incident)
                windows[launchPayload.incident.id]?.updateStatus(failed: false)
                // Coordinate `opened` persistence through FeedbackAttachmentCoordinator with the exact
                // prepared job key so a delayed task can never hide a replacement draft (S2-29).
                if launchPayload.attachedPublic != nil || launchPayload.attachedPrivate != nil {
                    let incidentID = launchPayload.incident.id
                    let expectedKey = launchPayload.preparedJobKey
                    Task {
                        await FeedbackAttachmentCoordinator.shared.markOpened(incident: incidentID, expectedKey: expectedKey)
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { pending.remove(pendingKey) }
            }
        }
    }

    /// Serial I/O queue for consuming Quick Look handoff and document transfer files off the main thread (Q9-16).
    private static let handoffReceiveQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackHandoffReceive", qos: .userInitiated)
    /// Test hook invoked on `handoffReceiveQueue` right before consuming a file-backed handoff (Q9-16).
    static var beforeHandoffConsumeForTesting: (() -> Void)?
    private final class ReceivedHandoffEntry {
        let incidentID: UUID
        weak var draft: IncidentDraft?
        let receivedAt: Date

        init(incidentID: UUID, draft: IncidentDraft, receivedAt: Date) {
            self.incidentID = incidentID
            self.draft = draft
            self.receivedAt = receivedAt
        }
    }
    /// Maps authenticated broker `operationID` -> presented host draft UUID and weak live draft
    /// reference so a retried handoff after XPC timeout or broker restart brings the single
    /// existing report OR materials editor forward instead of opening a duplicate window (Q14-06, Q31-02).
    private static var receivedHandoffByOperationID: [UUID: ReceivedHandoffEntry] = [:]

    static func resetReceivedHandoffDeduplicationForTesting() {
        receivedHandoffByOperationID.removeAll()
    }

    private static func pruneReceivedHandoffDeduplication(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-300)
        receivedHandoffByOperationID = receivedHandoffByOperationID.filter { $0.value.receivedAt > cutoff }
        if receivedHandoffByOperationID.count > 100 {
            let sorted = receivedHandoffByOperationID.sorted { $0.value.receivedAt < $1.value.receivedAt }
            for (key, _) in sorted.prefix(receivedHandoffByOperationID.count - 100) {
                receivedHandoffByOperationID.removeValue(forKey: key)
            }
        }
    }

    /// Test helper: drains pending async handoff-receive disk operations deterministically.
    static func waitForHandoffReceiveQueueForTesting() {
        handoffReceiveQueue.sync {}
    }

    static func receive(
        _ url: URL,
        handoffDirectory: URL = IncidentDocumentTransfer.directory,
        reportHandler: ((IncidentDraft, Bool) -> Void)? = nil,
        handoffFailureHandler: ((IncidentDraft) -> Void)? = nil
    ) -> Bool {
        guard url.scheme == "markdownpreview", url.host == "report-error" else { return false }
        let presentHandoffFailure: (IncidentDraft) -> Void = handoffFailureHandler ?? { failedDraft in
            showDraft(failedDraft, failed: false)
        }
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.count == 1, let value = items[0].value else {
            let incident = capture(.quickLook, reason: .operationFailed, stage: "handoff-expired")
            let fallbackDraft = IncidentDraft(incident)
            fallbackDraft.handoffMaterialUnavailableNotice = text("The Quick Look feedback handoff expired or could not be read. You can still describe the issue and continue here.")
            presentHandoffFailure(fallbackDraft)
            return true
        }
        let dispatchReport: (IncidentDraft, Bool) -> Void = reportHandler ?? { draft, review in
            report(draft, review: review)
        }
        if items[0].name == "handoff" {
            // Recognize the URL synchronously and consume the file-backed handoff + optional document
            // transfer on a serial I/O queue so a contending broker writer never blocks AppKit event handling (Q9-16).
            guard let token = UUID(uuidString: value) else {
                let incident = capture(.quickLook, reason: .operationFailed, stage: "handoff-expired")
                let fallbackDraft = IncidentDraft(incident)
                fallbackDraft.handoffMaterialUnavailableNotice = text("The Quick Look feedback handoff expired or could not be read. You can still describe the issue and continue here.")
                presentHandoffFailure(fallbackDraft)
                return true
            }
            let preConsumeHook = beforeHandoffConsumeForTesting
            handoffReceiveQueue.async {
                preConsumeHook?()
                let consumedRequest = try? IncidentFeedbackHandoff.consume(token: token, in: handoffDirectory)
                var consumedTransfer: IncidentDocumentTransfer? = nil
                var transferFailed = false
                if let request = consumedRequest, let transferToken = request.transferToken {
                    if let transfer = try? IncidentDocumentTransfer.consume(token: transferToken, in: handoffDirectory),
                       transfer.request.incident.id == request.incident.id {
                        consumedTransfer = transfer
                    } else {
                        transferFailed = true
                    }
                }
                DispatchQueue.main.async {
                    guard let request = consumedRequest else {
                        let incident = capture(.quickLook, reason: .operationFailed, stage: "handoff-expired")
                        let fallbackDraft = IncidentDraft(incident)
                        fallbackDraft.handoffMaterialUnavailableNotice = text("The Quick Look feedback handoff expired or could not be read. You can still describe the issue and continue here.")
                        presentHandoffFailure(fallbackDraft)
                        return
                    }
                    if let opID = request.operationID {
                        pruneReceivedHandoffDeduplication()
                        if let existingEntry = receivedHandoffByOperationID[opID],
                           let existingDraft = drafts[existingEntry.incidentID]
                            ?? windows[existingEntry.incidentID]?.draft
                            ?? liveMaterialDraftProvider?(existingEntry.incidentID)
                            ?? existingEntry.draft {
                            if request.materialReview == true {
                                materialPresenter?(existingDraft)
                            } else if request.followUp == true {
                                showFollowUp?()
                            } else {
                                dispatchReport(existingDraft, true)
                            }
                            return
                        }
                    }
                    let freshIncident = request.incident.withFreshIdentity()
                    let draft = IncidentDraft(freshIncident)
                    draft.includeDiagnostics = request.includeDiagnostics
                    draft.notes = request.notes
                    if let transfer = consumedTransfer {
                        draft.materialContext = FeedbackMaterialContext(
                            document: transfer.document,
                            sample: transfer.sample,
                            originalURL: nil,
                            provenance: "captured-quicklook-render-input",
                            displayName: transfer.displayName,
                            startLineOffset: transfer.startLineOffset ?? 0,
                            sourceFormat: transfer.sourceFormat ?? FeedbackDocumentFormat.infer(from: nil, displayName: transfer.displayName),
                            windowScope: transfer.windowScope ?? .full,
                            startLineUnknown: transfer.startLineUnknown ?? false
                        )
                    } else if transferFailed {
                        draft.handoffMaterialUnavailableNotice = text("The attached Quick Look document expired or could not be transferred. Choose the file again or continue without it.")
                    } else if request.materialUnavailableReason == "excerptExpired" {
                        draft.handoffMaterialUnavailableReason = "excerptExpired"
                        draft.handoffMaterialUnavailableNotice = text("The original document excerpt is no longer retained after many errors. The original error details were preserved.")
                    }
                    // Only enable document attachment by default when actual document material was transferred (S5-26).
                    draft.includeDocument = (draft.materialContext?.document != nil) && (request.includeDocument ?? true)
                    if let opID = request.operationID {
                        pruneReceivedHandoffDeduplication()
                        receivedHandoffByOperationID[opID] = ReceivedHandoffEntry(
                            incidentID: draft.incident.id,
                            draft: draft,
                            receivedAt: Date()
                        )
                    }
                    if request.materialReview == true {
                        // Carry validated optional source format, preview window scope, and line certainty
                        // in sample-only transfers while keeping document bytes and paths excluded (Q22-42).
                        if draft.materialContext == nil {
                            draft.materialContext = FeedbackMaterialContext(
                                document: nil,
                                sample: request.sample,
                                originalURL: nil,
                                provenance: "user-reviewed-fragment",
                                startLineOffset: request.startLineOffset ?? 0,
                                mode: "sample",
                                sourceFormat: request.sourceFormat ?? .markdown,
                                windowScope: request.windowScope ?? .full,
                                startLineUnknown: request.startLineUnknown ?? false
                            )
                        }
                        materialPresenter?(draft)
                        return
                    }
                    if request.followUp == true { showFollowUp?(); return }
                    dispatchReport(draft, true)
                }
            }
            return true
        }
        // Unauthenticated external URL: assign fresh identity, ignore caller transferToken, never merge
        // local drafts by caller UUID, and always require explicit review.
        guard items[0].name == "payload", value.utf8.count <= 24000,
              let data = Data(base64Encoded: value),
              let request = IncidentFeedbackRequest.decode(data) else {
            let incident = capture(.quickLook, reason: .operationFailed, stage: "handoff-expired")
            let fallbackDraft = IncidentDraft(incident)
            fallbackDraft.handoffMaterialUnavailableNotice = text("The Quick Look feedback handoff expired or could not be read. You can still describe the issue and continue here.")
            presentHandoffFailure(fallbackDraft)
            return true
        }
        let freshIncident = request.incident.withFreshIdentity()
        let draft = IncidentDraft(freshIncident)
        draft.includeDiagnostics = request.includeDiagnostics
        draft.notes = request.notes
        draft.includeDocument = false
        if request.materialUnavailableReason == "excerptExpired" {
            draft.handoffMaterialUnavailableReason = "excerptExpired"
            draft.handoffMaterialUnavailableNotice = text("The original document excerpt is no longer retained after many errors. The original error details were preserved.")
        }
        if request.materialReview == true {
            draft.materialContext = FeedbackMaterialContext(
                document: nil,
                sample: request.sample,
                originalURL: nil,
                provenance: "user-reviewed-fragment",
                startLineOffset: request.startLineOffset ?? 0,
                mode: "sample",
                sourceFormat: request.sourceFormat ?? .markdown,
                windowScope: request.windowScope ?? .full,
                startLineUnknown: request.startLineUnknown ?? false
            )
            materialPresenter?(draft)
            return true
        }
        if request.followUp == true { showFollowUp?(); return true }
        dispatchReport(draft, true)
        return true
    }

    enum QuickLookHostHandoffAction: Equatable {
        case hostMaterials
        case hostFollowUp
    }

    struct QuickLookHostHandoffFailure: Equatable {
        let action: QuickLookHostHandoffAction
        let outcome: SearchLaunchOutcome
        let attemptToken: UInt64

        init(action: QuickLookHostHandoffAction, outcome: SearchLaunchOutcome, attemptToken: UInt64 = 0) {
            self.action = action
            self.outcome = outcome
            self.attemptToken = attemptToken
        }
    }

    private struct HostHandoffAttemptKey: Hashable {
        let incidentID: UUID
        let action: QuickLookHostHandoffAction
    }

    private static var hostHandoffAttemptSequence: UInt64 = 0
    /// QS-15: Tracks the latest dispatched attempt token per `(incidentID, hostAction)` (including
    /// successes when no report window exists) so an older delayed timeout/failure can never
    /// clear opIDs or reopen a fallback panel after a newer attempt succeeded.
    private static var latestHostHandoffAttemptByKey: [HostHandoffAttemptKey: UInt64] = [:]

    private static func nextHostHandoffAttemptToken() -> UInt64 {
        hostHandoffAttemptSequence &+= 1
        return hostHandoffAttemptSequence
    }

    static func resetHostHandoffAttemptsForTesting() {
        latestHostHandoffAttemptByKey.removeAll()
    }
    static func rememberForTesting(_ incoming: IncidentDraft) -> (IncidentDraft, Bool) {
        remember(incoming)
    }

    /// Test seam overriding the Quick Look "Continue in FluxMarkdown" confirmation modal (Q20-08).
    static var confirmPrepareMaterialsForTesting: (() -> Bool)?

    static func prepareMaterials(_ incomingDraft: IncidentDraft, skipConfirmation: Bool = false) {
        if !isQuickLookProcess { materialPresenter?(incomingDraft); return }
        let (draft, _) = remember(incomingDraft)
        if !skipConfirmation {
            let confirmed: Bool
            if let hook = confirmPrepareMaterialsForTesting {
                confirmed = hook()
            } else {
                let alert = NSAlert()
                alert.messageText = text("Attach Reproduction Materials…")
                alert.informativeText = text("Continue in FluxMarkdown to choose what to share. The displayed fragment will be passed to FluxMarkdown only if you continue. Nothing is uploaded yet.")
                if let sample = draft.materialContext?.sample {
                    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 160))
                    let view = NSTextView(frame: scroll.bounds); view.string = sample; view.isEditable = false
                    scroll.documentView = view; scroll.hasVerticalScroller = true; alert.accessoryView = scroll
                }
                alert.addButton(withTitle: text("Continue in FluxMarkdown")); alert.addButton(withTitle: text("Cancel"))
                confirmed = (alert.runModal() == .alertFirstButtonReturn)
            }
            guard confirmed else { return }
        }
        // Freeze default non-general summary notes BEFORE the first attempt so an unconfirmed
        // fallback editor (`showDraft`) does not alter `notes` and split an unchanged retry onto
        // a second operationID, while including `includeDiagnostics` in the typed key so toggling
        // diagnostics mints a fresh operationID that reaches the host (Q26-08).
        draft.prepareDefaultContent()
        let opKey = IncidentDraft.QuickLookOperationKey(
            transport: .hostMaterials,
            includeDiagnostics: draft.includeDiagnostics,
            includeDocument: false,
            materialRevision: draft.materialRevision,
            notes: draft.notes,
            sample: draft.materialContext?.sample,
            sourceFormat: draft.materialContext?.sourceFormat,
            windowScope: draft.materialContext?.windowScope,
            startLineOffset: draft.materialContext?.startLineOffset,
            startLineUnknown: draft.materialContext?.startLineUnknown
        )
        var request = IncidentFeedbackRequest(incident: draft.incident, includeDiagnostics: draft.includeDiagnostics, notes: draft.notes)
        request.materialReview = true; request.sample = draft.materialContext?.sample
        if request.sample == nil && draft.handoffMaterialUnavailableReason == "excerptExpired" {
            request.materialUnavailableReason = "excerptExpired"
        }
        if let ctx = draft.materialContext {
            request.sourceFormat = ctx.sourceFormat
            request.windowScope = ctx.windowScope
            request.startLineOffset = ctx.startLineOffset
            request.startLineUnknown = ctx.startLineUnknown
        }
        request.operationID = draft.quickLookOperationID(for: opKey)
        let attemptToken = nextHostHandoffAttemptToken()
        let attemptKey = HostHandoffAttemptKey(incidentID: draft.incident.id, action: .hostMaterials)
        latestHostHandoffAttemptByKey[attemptKey] = attemptToken
        // Q29-27: Check exact payload-size violation BEFORE dispatching so a combined sample + notes
        // overflow reports the combined limit on the VERY FIRST attempt instead of a generic host
        // open failure or blaming the description alone on retry.
        if let violation = quickLookFeedbackRequestLimitViolation(draft, review: false, materialReview: true) {
            draft.clearQuickLookOperationID(for: opKey)
            showDraft(
                draft,
                failed: nil,
                hostHandoffFailure: QuickLookHostHandoffFailure(action: .hostMaterials, outcome: .failed, attemptToken: attemptToken),
                payloadLimitError: (transport: .hostMaterials, violation: violation)
            )
            return
        }
        guard let data = try? JSONEncoder().encode(request), IncidentFeedbackRequest.decode(data) != nil else {
            draft.clearQuickLookOperationID(for: opKey)
            showDraft(
                draft,
                failed: nil,
                hostHandoffFailure: QuickLookHostHandoffFailure(action: .hostMaterials, outcome: .failed, attemptToken: attemptToken),
                payloadLimitError: (transport: .hostMaterials, violation: .combinedPayloadExceeded)
            )
            return
        }
        let finish: (SearchLaunchOutcome) -> Void = { outcome in
            // QS-15: Ignore stale callbacks from attempts superseded by a newer attempt for the
            // same incident & host action (whether or not a window is currently open).
            guard latestHostHandoffAttemptByKey[attemptKey] == attemptToken else { return }
            if outcome != .unconfirmedTimeout {
                draft.clearQuickLookOperationID(for: opKey)
            }
            if outcome == .confirmed {
                windows[draft.incident.id]?.clearHostHandoffFailure(matching: .hostMaterials, attemptToken: attemptToken)
            } else {
                // QS-14: Pass `failed: nil` on host-only failures so an independent
                // `replyTrackingPending` state on an open report window is preserved.
                showDraft(draft, failed: nil, hostHandoffFailure: QuickLookHostHandoffFailure(action: .hostMaterials, outcome: outcome, attemptToken: attemptToken))
            }
        }
        if let outcomeSender = quickLookReportOutcomeSenderForTesting {
            outcomeSender(data, .hostMaterials, finish)
        } else if let sender = quickLookReportSenderForTesting {
            sender(data, false) { finish($0 ? .confirmed : .failed) }
        } else {
            SearchLaunchClient.reportErrorWithOutcome(data, completion: finish)
        }
    }
    static func openFollowUp(_ incident: ErrorIncident) {
        if !isQuickLookProcess { showFollowUp?(); return }
        let (draft, _) = remember(cachedDraft(for: incident.id) ?? IncidentDraft(incident))
        let opKey = IncidentDraft.QuickLookOperationKey(
            transport: .hostFollowUp,
            includeDiagnostics: false,
            includeDocument: false,
            materialRevision: 0,
            notes: "",
            sample: nil,
            sourceFormat: nil,
            windowScope: nil,
            startLineOffset: nil,
            startLineUnknown: nil
        )
        var request = IncidentFeedbackRequest(incident: incident, includeDiagnostics: false, notes: "")
        request.followUp = true
        request.operationID = draft.quickLookOperationID(for: opKey)
        let attemptToken = nextHostHandoffAttemptToken()
        let attemptKey = HostHandoffAttemptKey(incidentID: draft.incident.id, action: .hostFollowUp)
        latestHostHandoffAttemptByKey[attemptKey] = attemptToken
        guard let data = try? JSONEncoder().encode(request), IncidentFeedbackRequest.decode(data) != nil else {
            showDraft(draft, failed: nil, hostHandoffFailure: QuickLookHostHandoffFailure(action: .hostFollowUp, outcome: .failed, attemptToken: attemptToken))
            return
        }
        let finish: (SearchLaunchOutcome) -> Void = { outcome in
            // QS-15: Ignore stale callbacks from attempts superseded by a newer attempt.
            guard latestHostHandoffAttemptByKey[attemptKey] == attemptToken else { return }
            if outcome != .unconfirmedTimeout {
                draft.clearQuickLookOperationID(for: opKey)
            }
            if outcome == .confirmed {
                windows[draft.incident.id]?.clearHostHandoffFailure(matching: .hostFollowUp, attemptToken: attemptToken)
            } else {
                // QS-14: Pass `failed: nil` on host-only failures so `replyTrackingPending` survives.
                showDraft(draft, failed: nil, hostHandoffFailure: QuickLookHostHandoffFailure(action: .hostFollowUp, outcome: outcome, attemptToken: attemptToken))
            }
        }
        if let outcomeSender = quickLookReportOutcomeSenderForTesting {
            outcomeSender(data, .hostFollowUp, finish)
        } else if let sender = quickLookReportSenderForTesting {
            sender(data, false) { finish($0 ? .confirmed : .failed) }
        } else {
            SearchLaunchClient.reportErrorWithOutcome(data, completion: finish)
        }
    }
    static func retryHostHandoff(_ draft: IncidentDraft, action: QuickLookHostHandoffAction) {
        switch action {
        case .hostMaterials:
            prepareMaterials(draft, skipConfirmation: true)
        case .hostFollowUp:
            openFollowUp(draft.incident)
        }
    }

    /// Test hook allowing non-blocking verification of modal error presentations.
    static var alertPresenterForTesting: ((ErrorIncident, String?, String?, (() -> Void)?) -> Void)?
    /// Optional draft-aware test hook preserving exact `IncidentDraft` identity across retries (H-04).
    static var alertDraftPresenterForTesting: ((IncidentDraft, String?, String?, (() -> Void)?) -> Void)?

    static func present(_ incident: ErrorIncident, title: String? = nil, guidance: String? = nil, recoveryTitle: String? = nil, recovery: (() -> Void)? = nil) {
        let draft = cachedDraft(for: incident.id) ?? IncidentDraft(incident)
        present(draft, title: title, guidance: guidance, recoveryTitle: recoveryTitle, recovery: recovery)
    }

    static func present(_ draft: IncidentDraft, title: String? = nil, guidance: String? = nil, recoveryTitle: String? = nil, recovery: (() -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { present(draft, title: title, guidance: guidance, recoveryTitle: recoveryTitle, recovery: recovery) }; return
        }
        let incident = draft.incident
        if let draftHook = alertDraftPresenterForTesting {
            draftHook(draft, guidance, recoveryTitle, recovery)
            return
        }
        if let hook = alertPresenterForTesting {
            hook(incident, guidance, recoveryTitle, recovery)
            return
        }
        let alert = NSAlert()
        alert.messageText = text(title ?? incident.displayTitle)
        alert.informativeText = text(guidance ?? incident.guidance)
        if let recoveryTitle, recovery != nil { alert.addButton(withTitle: text(recoveryTitle)) }
        alert.addButton(withTitle: text("Report This Problem"))
        alert.addButton(withTitle: text("Close"))
        alert.accessoryView = IncidentFeedbackControls(draft: draft)
        let response = alert.runModal()
        let reportIndex = recovery == nil || recoveryTitle == nil ? 0 : 1
        let selected = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        // Complete the original modal before presenting an editor or browser handoff.
        if selected == reportIndex {
            // Q30-04 & Q30-16: Freeze default notes BEFORE the first broker dispatch so an untouched
            // retry after timeout keeps the exact same operationID, carry `unconfirmed` into the
            // fallback window, and surface `.confirmedTrackingPending` with the tracking-only retry!
            draft.prepareDefaultContent()
            report(
                draft,
                onDeliveryFailure: { failedDraft, unconfirmed in
                    showDraft(failedDraft, failed: true, unconfirmed: unconfirmed)
                },
                onTrackingPending: { pendingDraft in
                    showDraft(pendingDraft, failed: false, trackingPending: true)
                }
            )
        }
        else if selected == 0 && reportIndex == 1 { recovery?() }
    }

    static func showDraft(
        _ incoming: IncidentDraft,
        failed: Bool? = false,
        unconfirmed: Bool = false,
        bringForward: Bool = true,
        forceInvalidateConsent: Bool = false,
        hostHandoffFailure: QuickLookHostHandoffFailure? = nil,
        trackingPending: Bool? = nil,
        payloadLimitError: (transport: QuickLookFeedbackTransport, violation: QuickLookPayloadLimitViolation)? = nil
    ) {
        let (draft, rememberedChange) = remember(incoming)
        let materialChanged = forceInvalidateConsent || rememberedChange
        draft.prepareDefaultContent()
        let shouldPresent = bringForward && !FeedbackPanelStyle.isRunningUnderXCTest
        if let existing = windows[draft.incident.id] {
            existing.refreshFromDraft(
                invalidateConsent: materialChanged,
                failed: failed,
                unconfirmed: unconfirmed,
                hostHandoffFailure: hostHandoffFailure,
                trackingPending: trackingPending,
                payloadLimitError: payloadLimitError
            )
            if shouldPresent { existing.showWindow(nil); NSApp.activate(ignoringOtherApps: true); existing.window?.makeKeyAndOrderFront(nil) }
            return
        }
        let controller = IncidentReportWindow(draft: draft)
        windows[draft.incident.id] = controller
        controller.onClose = {
            windows.removeValue(forKey: draft.incident.id)
            // Evict drafts that were already popped past the 100-entry bound while their window remained open (S5-30).
            if !draftOrder.contains(draft.incident.id) {
                drafts.removeValue(forKey: draft.incident.id)
            }
        }
        controller.updateStatus(
            failed: failed,
            unconfirmed: unconfirmed,
            hostHandoffFailure: hostHandoffFailure,
            trackingPending: trackingPending
        )
        if let payloadLimitError {
            controller.presentQuickLookPayloadSizeError(
                for: payloadLimitError.transport,
                violation: payloadLimitError.violation
            )
        }
        if shouldPresent { controller.showWindow(nil); NSApp.activate(ignoringOtherApps: true); controller.window?.makeKeyAndOrderFront(nil) }
    }
    static func showLatest() {
        guard let incident = store.incidents.last(where: { $0.phase == .failed || $0.phase == .timeout }) else { return }
        // H30-08: Route Review Last Error through the same bounded supplement-collection review
        // path as `report(..., review: true)` so the diagnostics shown for inspection match the
        // exact payload submitted to GitHub (and timeout freezes the partial result).
        report(cachedDraft(for: incident.id) ?? IncidentDraft(incident), review: true)
    }
    static func windowForTesting(incidentID: UUID) -> IncidentReportWindow? {
        windows[incidentID]
    }
    static var registeredWindowCountForTesting: Int {
        windows.count
    }
    static func cachedDraftCountForTesting() -> Int {
        drafts.count
    }
    static func hasCachedDraftForTesting(incidentID: UUID) -> Bool {
        drafts[incidentID] != nil
    }
}

final class RendererErrorRegistry {
    var onFailure: ((IncidentDraft) -> Void)?
    /// Returning variant allowing the host to signal whether recovery was actually presented
    /// (returning `false` lets `ErrorFeedback.report` fall back to an independent native window, H14-16).
    var onFailureHandled: ((IncidentDraft) -> Bool)?
    /// Outcome-aware failure presenter preserving `unconfirmed` timeout semantics across Quick Look handoffs (Q15-09).
    var onDeliveryFailure: ((IncidentDraft, Bool) -> Bool)?
    /// Presents the non-destructive reply-tracking warning when GitHub opened yet local marker
    /// persistence failed or timed out for a renderer-owned incident report (Q24-11).
    var onTrackingPending: ((IncidentDraft) -> Void)?
    var onRecover: ((ErrorIncident) -> Void)?
    private(set) var scope = UUID()
    /// Monotonic per-document epoch incremented ONLY on full document switches (`beginDocument()`),
    /// staying unchanged across same-file staged reloads (`commitStagedDocument`) so accepted
    /// in-flight feedback handoffs keep their recovery UI on same-file refreshes (Q15-10).
    private(set) var documentEpoch: UInt64 = 0
    private struct EvictedIncidentRecord {
        let incident: ErrorIncident
        let contextExpired: Bool
    }
    private var incidents: [String: ErrorIncident] = [:]
    private var rendererOrder: [String] = []
    private var evictedIncidents: [String: EvictedIncidentRecord] = [:]
    private var evictedOrder: [String] = []
    var sourceContext: (() -> (String, URL?)?)?
    var sourceLineOffset: (() -> Int)?
    var sourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?
    var sourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))?
    var captureSettingsOverrides: (() -> [String: Any])?
    private var contexts: [String: FeedbackMaterialContext] = [:]

    // Staged next-document scope for same-file reloads waiting on selection or async DOM commit (S2-05).
    private var stagedScope: UUID?
    private var stagedSourceContext: (() -> (String, URL?)?)?
    private var stagedSourceLineOffset: (() -> Int)?
    private var stagedSourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?
    private var stagedSourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))?
    private var stagedCaptureSettingsOverrides: (() -> [String: Any])?
    // Pending candidate context for same-scope incremental Follow appends so paused or rejected
    // appends never overwrite the retained page's live feedback source before DOM commit (Q25-02).
    private var pendingSameScopeRenderVersion: Int?
    private var pendingSameScopeGeneration: String?
    private var pendingSameScopeSourceContext: (() -> (String, URL?)?)?
    private var pendingSameScopeSourceLineOffset: (() -> Int)?
    private var pendingSameScopeSourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?
    private var pendingSameScopeSourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))?
    private var pendingSameScopeCaptureSettingsOverrides: (() -> [String: Any])?
    /// Q30-09 & Q31-13: Tracks confirmed in-place appearance and font-size updates on the active
    /// committed document scope for FUTURE incidents without mutating already-recorded incidents.
    private var liveSessionPreferredAppearanceMode: String?
    private var liveSessionBaseFontSize: Double?
    private var liveSessionFinderPaneFontSize: Double?

    func updateCurrentPreferredAppearanceMode(_ mode: String) {
        liveSessionPreferredAppearanceMode = mode
    }

    func updateCurrentFontSize(_ fontSize: Double, isCompact: Bool) {
        if isCompact {
            liveSessionFinderPaneFontSize = fontSize
        } else {
            liveSessionBaseFontSize = fontSize
        }
    }

    private func mergedCurrentSettingsOverrides() -> [String: Any] {
        var overrides = captureSettingsOverrides?() ?? [:]
        if let mode = liveSessionPreferredAppearanceMode {
            overrides["preferredAppearanceMode"] = mode
        }
        if let baseFont = liveSessionBaseFontSize {
            overrides["baseFontSize"] = baseFont
        }
        if let finderFont = liveSessionFinderPaneFontSize {
            overrides["finderPaneFontSize"] = finderFont
        }
        return overrides
    }

    func beginDocument() -> String {
        documentEpoch &+= 1
        liveSessionPreferredAppearanceMode = nil
        liveSessionBaseFontSize = nil
        liveSessionFinderPaneFontSize = nil
        return rotateScopeForSameDocument()
    }

    /// Rotates the active renderer feedback scope for a same-document reset (e.g. forced Source
    /// view reload or WebContent rebuild) WITHOUT advancing `documentEpoch`, so in-flight feedback
    /// handoffs for the same document still deliver their fallback overlay on failure/timeout (Q17-03).
    func rotateScopeForSameDocument() -> String {
        scope = UUID()
        stagedScope = nil
        stagedSourceContext = nil
        stagedSourceLineOffset = nil
        stagedSourceVirtualWrapperLines = nil
        stagedSourceWindowMetadata = nil
        stagedCaptureSettingsOverrides = nil
        discardSameScopeContext()
        incidents.removeAll()
        rendererOrder.removeAll()
        evictedIncidents.removeAll()
        evictedOrder.removeAll()
        contexts.removeAll()
        sourceContext = nil
        sourceLineOffset = nil
        sourceVirtualWrapperLines = nil
        sourceWindowMetadata = nil
        captureSettingsOverrides = nil
        liveSessionBaseFontSize = nil
        liveSessionFinderPaneFontSize = nil
        return scope.uuidString
    }

    /// Allocates an upcoming scope without tearing down the currently displayed DOM's incidents/controls
    /// until the renderer notifies `domCommitted` (S2-05).
    func stageDocument() -> String {
        let next = UUID()
        stagedScope = next
        stagedSourceContext = nil
        stagedSourceLineOffset = nil
        stagedSourceVirtualWrapperLines = nil
        stagedSourceWindowMetadata = nil
        stagedCaptureSettingsOverrides = nil
        discardSameScopeContext()
        return next.uuidString
    }

    func setStagedContext(
        forGeneration generation: String,
        sourceContext: (() -> (String, URL?)?)?,
        sourceLineOffset: (() -> Int)?,
        sourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?,
        sourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))? = nil,
        captureSettingsOverrides: (() -> [String: Any])?
    ) {
        if stagedScope?.uuidString == generation {
            stagedSourceContext = sourceContext
            stagedSourceLineOffset = sourceLineOffset
            stagedSourceVirtualWrapperLines = sourceVirtualWrapperLines
            stagedSourceWindowMetadata = sourceWindowMetadata
            stagedCaptureSettingsOverrides = captureSettingsOverrides
        } else if scope.uuidString == generation {
            self.sourceContext = sourceContext
            self.sourceLineOffset = sourceLineOffset
            self.sourceVirtualWrapperLines = sourceVirtualWrapperLines
            self.sourceWindowMetadata = sourceWindowMetadata
            self.captureSettingsOverrides = captureSettingsOverrides
            self.liveSessionPreferredAppearanceMode = nil
            self.liveSessionBaseFontSize = nil
            self.liveSessionFinderPaneFontSize = nil
        }
    }

    var hasStagedScope: Bool { stagedScope != nil }

    func scopeUUID(forGeneration generation: String) -> UUID {
        if stagedScope?.uuidString == generation, let staged = stagedScope { return staged }
        return scope
    }

    /// Discards an uncommitted staged scope when a render times out or is cancelled so a late
    /// `domCommitted` message can never promote a timed-out reload (Q7-04).
    func discardStagedDocument(generation: String) {
        guard stagedScope?.uuidString == generation else { return }
        discardAllStagedDocuments()
    }

    /// Stages candidate feedback source/settings for an in-flight same-scope incremental Follow
    /// append without mutating the currently displayed page's live context until commit (Q25-02).
    func stageSameScopeContext(
        forGeneration generation: String,
        renderVersion: Int,
        sourceContext: (() -> (String, URL?)?)?,
        sourceLineOffset: (() -> Int)?,
        sourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?,
        sourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))? = nil,
        captureSettingsOverrides: (() -> [String: Any])?
    ) {
        guard scope.uuidString == generation else { return }
        pendingSameScopeRenderVersion = renderVersion
        pendingSameScopeGeneration = generation
        pendingSameScopeSourceContext = sourceContext
        pendingSameScopeSourceLineOffset = sourceLineOffset
        pendingSameScopeSourceVirtualWrapperLines = sourceVirtualWrapperLines
        pendingSameScopeSourceWindowMetadata = sourceWindowMetadata
        pendingSameScopeCaptureSettingsOverrides = captureSettingsOverrides
    }

    @discardableResult
    func commitSameScopeContext(forGeneration generation: String, renderVersion: Int? = nil) -> Bool {
        guard scope.uuidString == generation,
              pendingSameScopeGeneration == generation,
              let pendingVer = pendingSameScopeRenderVersion,
              renderVersion == nil || renderVersion == pendingVer else {
            return false
        }
        if let ctx = pendingSameScopeSourceContext { sourceContext = ctx }
        if let offset = pendingSameScopeSourceLineOffset { sourceLineOffset = offset }
        if let wrapper = pendingSameScopeSourceVirtualWrapperLines { sourceVirtualWrapperLines = wrapper }
        if let meta = pendingSameScopeSourceWindowMetadata { sourceWindowMetadata = meta }
        if let overrides = pendingSameScopeCaptureSettingsOverrides { captureSettingsOverrides = overrides }
        discardSameScopeContext()
        return true
    }

    func discardSameScopeContext(forRenderVersion renderVersion: Int? = nil) {
        if let renderVersion, pendingSameScopeRenderVersion != renderVersion { return }
        pendingSameScopeRenderVersion = nil
        pendingSameScopeGeneration = nil
        pendingSameScopeSourceContext = nil
        pendingSameScopeSourceLineOffset = nil
        pendingSameScopeSourceVirtualWrapperLines = nil
        pendingSameScopeSourceWindowMetadata = nil
        pendingSameScopeCaptureSettingsOverrides = nil
    }

    /// Discards any uncommitted staged scope (e.g. on WebContent process termination, H11-08).
    func discardAllStagedDocuments() {
        stagedScope = nil
        stagedSourceContext = nil
        stagedSourceLineOffset = nil
        stagedSourceVirtualWrapperLines = nil
        stagedSourceWindowMetadata = nil
        stagedCaptureSettingsOverrides = nil
        discardSameScopeContext()
    }

    /// Atomically promotes a staged scope to active when the new DOM commits (S2-05).
    @discardableResult
    func commitStagedDocument(generation: String) -> Bool {
        guard let staged = stagedScope, staged.uuidString == generation else { return false }
        scope = staged
        incidents.removeAll()
        rendererOrder.removeAll()
        evictedIncidents.removeAll()
        evictedOrder.removeAll()
        contexts.removeAll()
        sourceContext = stagedSourceContext
        sourceLineOffset = stagedSourceLineOffset
        sourceVirtualWrapperLines = stagedSourceVirtualWrapperLines
        sourceWindowMetadata = stagedSourceWindowMetadata
        captureSettingsOverrides = stagedCaptureSettingsOverrides
        liveSessionBaseFontSize = nil
        liveSessionFinderPaneFontSize = nil
        stagedScope = nil
        stagedSourceContext = nil
        stagedSourceLineOffset = nil
        stagedSourceVirtualWrapperLines = nil
        stagedSourceWindowMetadata = nil
        stagedCaptureSettingsOverrides = nil
        discardSameScopeContext()
        return true
    }
    func hasRendererIncident(kind: FailureKind) -> Bool {
        rendererOrder.contains { incidents[$0]?.kind == kind }
    }

    func nativeFailure(
        _ kind: FailureKind,
        phase: IncidentPhase = .failed,
        error: Error? = nil,
        reason: IncidentReason? = nil,
        renderingBlocker: FailureKind? = nil,
        stage: String? = nil,
        forGeneration generation: String? = nil,
        settingsOverrides explicitOverrides: [String: Any]? = nil
    ) -> ErrorIncident {
        let targetScope: UUID
        let resolvedOverrides: [String: Any]
        if let generation {
            if stagedScope?.uuidString == generation, let staged = stagedScope {
                targetScope = staged
                resolvedOverrides = explicitOverrides ?? stagedCaptureSettingsOverrides?() ?? [:]
            } else if scope.uuidString == generation {
                targetScope = scope
                resolvedOverrides = explicitOverrides ?? mergedCurrentSettingsOverrides()
            } else if let parsed = UUID(uuidString: generation) {
                targetScope = parsed
                resolvedOverrides = explicitOverrides ?? [:]
            } else {
                targetScope = scope
                resolvedOverrides = explicitOverrides ?? mergedCurrentSettingsOverrides()
            }
        } else {
            targetScope = scope
            resolvedOverrides = explicitOverrides ?? mergedCurrentSettingsOverrides()
        }
        let useCached = Thread.isMainThread
        let settingsSignature = ErrorFeedback.effectiveDiagnosticDeduplicationSignature(
            for: kind,
            settingsOverrides: resolvedOverrides,
            useCachedPreferences: useCached
        )
        let key = "native:\(targetScope.uuidString):" + kind.rawValue + ":" + phase.rawValue + ":" + (reason?.rawValue ?? "none") + ":" + (renderingBlocker?.rawValue ?? "none") + ":" + (stage ?? "none") + ":" + settingsSignature
        let codes = ErrorIncident(kind: kind, source: .app, phase: phase, error: error).codes
        if let existing = incidents[key], existing.codes == codes { return existing }
        let incident = ErrorFeedback.capture(
            kind,
            error: error,
            phase: phase,
            scope: targetScope,
            reason: reason,
            renderingBlocker: renderingBlocker,
            stage: stage,
            settingsOverrides: resolvedOverrides,
            useCachedPreferences: useCached
        )
        // Cache only incidents bound to the currently committed scope; staged/pre-commit failures
        // preserve distinct identities across failed revisions (Q8-05).
        if targetScope == scope {
            incidents[key] = incident
        }
        return incident
    }
    private func recordRendererIncident(id: String, kind: FailureKind, reason: IncidentReason?, recoveryAction: RendererRecoveryAction?, lineStart: Int?, lineEnd: Int?) -> ErrorIncident {
        while rendererOrder.count >= 100 {
            let oldest = rendererOrder.removeFirst()
            let hadContext = (contexts.removeValue(forKey: oldest) != nil)
            if let old = incidents.removeValue(forKey: oldest) {
                // Retain the exact frozen ErrorIncident metadata (original ID, date, reason, settings)
                // on eviction while flagging that optional excerpt context expired so later inspection
                // never substitutes a brand-new identity or newer settings/content (Q22-47).
                evictedIncidents[oldest] = EvictedIncidentRecord(incident: old, contextExpired: hadContext)
                evictedOrder.append(oldest)
                if evictedOrder.count > 1000 {
                    let drop = evictedOrder.removeFirst()
                    evictedIncidents.removeValue(forKey: drop)
                }
            }
        }
        let incident = ErrorFeedback.capture(
            kind,
            scope: scope,
            reason: reason,
            recoveryAction: recoveryAction,
            settingsOverrides: mergedCurrentSettingsOverrides(),
            useCachedPreferences: Thread.isMainThread
        )
        incidents[id] = incident
        rendererOrder.append(id)
        if let (document, url) = sourceContext?() {
            let offset = sourceLineOffset?() ?? 0
            let wrapper = sourceVirtualWrapperLines?() ?? (leading: 0, trailing: 0)
            let meta = sourceWindowMetadata?()
            contexts[id] = FeedbackMaterialContext.captured(
                document: document,
                url: url,
                first: lineStart,
                last: lineEnd,
                startLineOffset: offset,
                virtualWrapperLeadingLines: wrapper.leading,
                virtualWrapperTrailingLines: wrapper.trailing,
                sourceFormat: meta?.format,
                windowScope: meta?.scope ?? .full,
                startLineUnknown: meta?.startLineUnknown ?? false
            )
        }
        return incident
    }
    func receive(_ body: [String: Any]) -> (incident: ErrorIncident, action: String)? {
        guard Set(body.keys).isSubset(of: Set(["action", "kind", "generation", "id", "reason", "recoveryAction", "lineStart", "lineEnd"])),
              let action = body["action"] as? String, ["record", "report", "inspect", "recover", "materials", "followUp"].contains(action),
              let generation = body["generation"] as? String, generation == scope.uuidString,
              let id = body["id"] as? String, id.utf8.count <= 32, !id.isEmpty, id.allSatisfy(\.isNumber),
              let rawKind = body["kind"] as? String, let kind = FailureKind(rawValue: rawKind),
              [.renderer, .source, .mermaid, .typst, .graphviz, .vega, .math, .search, .images, .copy, .link].contains(kind) else { return nil }
        let lineStart: Int?
        let lineEnd: Int?
        if body["lineStart"] != nil || body["lineEnd"] != nil {
            guard let first = body["lineStart"] as? Int, let last = body["lineEnd"] as? Int,
                  first > 0, first <= 100_000_000, last >= first, last <= 100_000_000, last - first < 100 else { return nil }
            lineStart = first
            lineEnd = last
        } else {
            lineStart = nil
            lineEnd = nil
        }
        let reason: IncidentReason?
        if let raw = body["reason"] {
            guard let value = raw as? String, let parsed = IncidentReason(rawValue: value) else { return nil }
            reason = parsed
        } else { reason = nil }
        let recoveryAction: RendererRecoveryAction?
        if let raw = body["recoveryAction"] {
            guard let value = raw as? String, let parsed = RendererRecoveryAction(rawValue: value) else { return nil }
            recoveryAction = parsed
        } else { recoveryAction = nil }
        if action == "record" {
            if incidents[id] == nil {
                _ = recordRendererIncident(id: id, kind: kind, reason: reason, recoveryAction: recoveryAction, lineStart: lineStart, lineEnd: lineEnd)
            }
        }
        if let incident = incidents[id], incident.kind == kind {
            return (incident, action)
        }
        // If a previously registered control was evicted under Follow/100+ errors, return the
        // preserved immutable incident metadata rather than fabricating a new incident or
        // recapturing current settings/source (Q22-47).
        if action != "record", let evicted = evictedIncidents[id], evicted.incident.kind == kind {
            return (evicted.incident, action)
        }
        return nil
    }
    internal func materialContextForTesting(id: String) -> FeedbackMaterialContext? {
        contexts[id]
    }

    func handle(_ body: Any) {
        guard let body = body as? [String: Any], let event = receive(body) else { return }
        if event.action == "recover" { onRecover?(event.incident); return }
        // Bind accepted handoff failures to the preview document epoch (not the transient render scope)
        // so same-file content refreshes never drop failure UI while document switches still isolate overlays (Q15-09, Q15-10).
        let capturedDocEpoch = documentEpoch
        let onFailureHandled: (IncidentDraft, Bool) -> Bool = { [weak self] draft, unconfirmed in
            guard let self, self.documentEpoch == capturedDocEpoch else { return false }
            if let outcomeHandler = self.onDeliveryFailure {
                return outcomeHandler(draft, unconfirmed)
            }
            if let handled = self.onFailureHandled {
                return handled(draft)
            }
            if let legacy = self.onFailure {
                legacy(draft)
                return true
            }
            return false
        }
        let onTrackingPendingCallback: (IncidentDraft) -> Void = { [weak self] draft in
            guard let self, self.documentEpoch == capturedDocEpoch else { return }
            self.onTrackingPending?(draft)
        }
        let draft = IncidentDraft(event.incident)
        if let id = body["id"] as? String {
            if let ctx = contexts[id] {
                draft.materialContext = ctx
            } else if let evicted = evictedIncidents[id], evicted.contextExpired {
                draft.handoffMaterialUnavailableReason = "excerptExpired"
                draft.handoffMaterialUnavailableNotice = ErrorFeedback.text("The original document excerpt is no longer retained after many errors. The original error details were preserved.")
            }
        }
        if event.action == "report" { ErrorFeedback.report(draft, onDeliveryFailureHandled: onFailureHandled, onTrackingPending: onTrackingPendingCallback) }
        if event.action == "inspect" { ErrorFeedback.report(draft, review: true, onDeliveryFailureHandled: onFailureHandled, onTrackingPending: onTrackingPendingCallback) }
        if event.action == "materials" { ErrorFeedback.prepareMaterials(draft) }
        if event.action == "followUp" { ErrorFeedback.openFollowUp(event.incident) }
    }
}

final class ErrorActionButton: NSButton {
    private let actionBlock: () -> Void
    init(title: String, action: @escaping () -> Void) {
        actionBlock = action
        super.init(frame: .zero)
        self.title = title; bezelStyle = .rounded; target = self; self.action = #selector(activate)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func activate() { actionBlock() }
}

/// Foundation recovery options integrate with system-presented document errors.
struct DocumentReadFailure: LocalizedError, RecoverableError, CustomNSError {
    let incident: ErrorIncident
    init(kind: FailureKind, error: Error, reason: IncidentReason? = nil) {
        incident = ErrorFeedback.capture(kind, error: error, reason: reason)
    }
    var errorDescription: String? { ErrorFeedback.text(incident.kind.title) }
    var recoverySuggestion: String? { ErrorFeedback.text(incident.guidance) + "\n\n" + ErrorFeedback.disclosure }
    var recoveryOptions: [String] { ["Choose Another File", "Report This Problem", "Review Feedback…", "Close"].map(ErrorFeedback.text) }
    static var errorDomain: String { "com.xykong.Markdown.DocumentRead" }
    var errorCode: Int {
        if incident.kind == .fileTooLarge { return CocoaError.fileReadTooLarge.rawValue }
        if incident.isEncodingFailure { return CocoaError.fileReadInapplicableStringEncoding.rawValue }
        return CocoaError.fileReadCorruptFile.rawValue
    }
    var errorUserInfo: [String: Any] {
        [NSLocalizedDescriptionKey: errorDescription ?? "", NSLocalizedRecoverySuggestionErrorKey: recoverySuggestion ?? "",
         NSLocalizedRecoveryOptionsErrorKey: recoveryOptions, NSRecoveryAttempterErrorKey: DocumentErrorRecoveryAttempter(failure: self)]
    }
    func attemptRecovery(optionIndex: Int) -> Bool {
        DispatchQueue.main.async {
            if optionIndex == 0 { NSDocumentController.shared.openDocument(nil) }
            if optionIndex == 1 { ErrorFeedback.report(IncidentDraft(incident)) }
            if optionIndex == 2 { ErrorFeedback.report(IncidentDraft(incident), review: true) }
        }
        // Choosing another file or reporting handles the error, but does not make
        // the original read succeed. Do not ask AppKit to treat it as recovered.
        return false
    }
}

/// AppKit invokes these Objective-C selectors, not the Swift RecoverableError witness.
final class DocumentErrorRecoveryAttempter: NSObject {
    let failure: DocumentReadFailure
    init(failure: DocumentReadFailure) { self.failure = failure }

    override func attemptRecovery(fromError error: Error, optionIndex: Int) -> Bool {
        guard (0...3).contains(optionIndex) else { return false }
        return failure.attemptRecovery(optionIndex: optionIndex)
    }

    override func attemptRecovery(fromError error: Error, optionIndex: Int, delegate: Any?, didRecoverSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        let recovered = attemptRecovery(fromError: error, optionIndex: optionIndex)
        guard let target = delegate as? NSObject, let selector = didRecoverSelector,
              target.responds(to: selector), let implementation = target.method(for: selector) else { return }
        typealias RecoveryCallback = @convention(c) (AnyObject, Selector, Bool, UnsafeMutableRawPointer?) -> Void
        unsafeBitCast(implementation, to: RecoveryCallback.self)(target, selector, recovered, contextInfo)
    }
}

extension DiagramBlockerEngine {
    var failureKind: FailureKind {
        switch self {
        case .mermaid: return .mermaid
        case .vega: return .vega
        case .graphviz: return .graphviz
        case .typst: return .typst
        }
    }

    static func failureKind(for engine: DiagramBlockerEngine?) -> FailureKind {
        engine?.failureKind ?? .diagram
    }
}
