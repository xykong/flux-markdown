import AppKit
import Combine

/// Optional content-sharing UI. Nothing is uploaded by package preparation.
final class FeedbackMaterialWindow: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    struct MaterialSlot: Equatable, Codable {
        var text: String
        var originalURL: URL?
        var provenance: String
        var displayName: String?
        var resources: [URL]
    }

    /// Arbitrates ZIP cancellation against the final atomic write so a cancelled operation
    /// never overwrites an existing file and a committed write is reported accurately (H10-48).
    private final class ZIPCommitArbiter: @unchecked Sendable {
        enum State {
            case running
            case committing
            case committed
            case cancelled
        }
        private let lock = NSLock()
        private var state: State = .running
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }; return state == .cancelled
        }
        var didCommit: Bool {
            lock.lock(); defer { lock.unlock() }; return state == .committed
        }
        func tryBeginCommit() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard state == .running else { return false }
            state = .committing
            return true
        }
        func markCommitted() {
            lock.lock(); defer { lock.unlock() }
            if state == .committing { state = .committed }
        }
        @discardableResult
        func tryCancelBeforeCommit() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard state == .running else { return false }
            state = .cancelled
            return true
        }
    }

    private struct DestinationSupersededError: Error {}

    /// Complete non-recursive snapshot preserved when choosing Keep Both on a spill restore
    /// conflict so EVERY slot (sample, document, previous document, resources, and mode) survives
    /// close & reopen without dropping inactive edits or clobbering `previousDocumentSlot` (H15-07).
    struct RetainedConflictSnapshot: Equatable, Codable {
        var sampleSlot: MaterialSlot
        var documentSlot: MaterialSlot?
        var previousDocumentSlot: MaterialSlot?
        var activeModeIndex: Int
        var includeDiagnostics: Bool
        var diagnosticsEditRevision: UInt64
        var diagnosticsContentRevision: UInt64
        var explicitDiagnosticsChoice: Bool
        var customDiagnostics: String?
        var notes: String
        var textEditRevision: UInt64

        var approximateByteSize: Int {
            sampleSlot.text.utf8.count
                + (documentSlot?.text.utf8.count ?? 0)
                + (previousDocumentSlot?.text.utf8.count ?? 0)
                + (customDiagnostics?.utf8.count ?? 0)
                + notes.utf8.count
        }
    }

    private struct PreservedMaterialState: Codable {
        var stateVersion: UUID? = nil
        var sampleSlot: MaterialSlot
        var documentSlot: MaterialSlot?
        var previousDocumentSlot: MaterialSlot?
        var activeModeIndex: Int
        var includeDiagnostics: Bool
        var diagnosticsEditRevision: UInt64
        var diagnosticsContentRevision: UInt64
        var explicitDiagnosticsChoice: Bool
        var customDiagnostics: String?
        var notes: String
        var textEditRevision: UInt64
        var alternateSnapshot: RetainedConflictSnapshot? = nil

        var approximateByteSize: Int {
            sampleSlot.text.utf8.count
                + (documentSlot?.text.utf8.count ?? 0)
                + (previousDocumentSlot?.text.utf8.count ?? 0)
                + (customDiagnostics?.utf8.count ?? 0)
                + notes.utf8.count
                + (alternateSnapshot?.approximateByteSize ?? 0)
        }

        func asConflictSnapshot() -> RetainedConflictSnapshot {
            RetainedConflictSnapshot(
                sampleSlot: sampleSlot,
                documentSlot: documentSlot,
                previousDocumentSlot: previousDocumentSlot,
                activeModeIndex: activeModeIndex,
                includeDiagnostics: includeDiagnostics,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                customDiagnostics: customDiagnostics,
                notes: notes,
                textEditRevision: textEditRevision
            )
        }
    }

    private enum SpillSlotKind: String, Hashable {
        case primary
        case secondary
    }

    /// Independent cross-lifetime tracker of protected/unreadable/conflicting disk spill slots
    /// and verified adopted slot versions so closing & reopening a small RAM fallback NEVER
    /// clears protection or allows another incident's quota cleanup to delete a sole copy (H15-04, H15-05, H15-06).
    private struct SpillProtectionRecord {
        var protectedSlots: Set<SpillSlotKind> = []
        var lastError: Error? = nil
    }

    private struct QuotaRedundancySnapshot {
        let protectedFilenames: Set<String>
        let backedVersionByFilename: [String: UUID]
    }

    private enum StatusMessageKind: Equatable {
        case none
        case preparingDocument
        case key(String, tone: FeedbackStatusBanner.Tone = .warning)
        case literal(String, tone: FeedbackStatusBanner.Tone = .success)
    }

    private enum SpillLoadOutcome {
        case absent
        case restored(PreservedMaterialState, fileURL: URL)
        case unreadable(Error, fileURL: URL)
    }

    private enum PendingCloseDisposition {
        case none
        case alreadyPreserved
        case discard
    }

    private enum ZIPVerificationOutcome {
        case valid
        case changed
        case readFailed(Error)
    }

    private static let maxPreservedEntryCount = 64
    static var maxPreservedByteBudgetForTesting: Int?
    static var maxSpillEntryBytesForTesting: Int?
    static var maxSpillTotalBytesForTesting: Int?
    static var zipInputLimitForTesting: Int?
    static var resourceBudgetProbeTimeoutForTesting: TimeInterval?
    private static var maxPreservedByteBudget: Int { maxPreservedByteBudgetForTesting ?? (24 * 1024 * 1024) }
    private static var maxSpillEntryBytes: Int { maxSpillEntryBytesForTesting ?? (48 * 1024 * 1024) }
    private static var maxSpillTotalBytes: Int { maxSpillTotalBytesForTesting ?? (64 * 1024 * 1024) }
    /// Serialized background worker owning ALL spill reads, writes, quota enumeration, unlinks,
    /// and package resource-budget probes so opening/closing never stalls the main event loop (H15-16).
    private static let spillIOQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackMaterialSpillIO", qos: .userInitiated)
    private static var retained: [UUID: FeedbackMaterialWindow] = [:]
    private static var preservedStates: [UUID: PreservedMaterialState] = [:]
    private static var preservedOrder: [UUID] = []
    private static var spillProtectionByIncident: [UUID: SpillProtectionRecord] = [:]
    private static var activeEditorAdoptedSlotVersions: [UUID: [SpillSlotKind: UUID]] = [:]
    /// Optional test overrides for spill I/O, close-confirmation alert, and plain-text save (H12-13, H13-01, H13-11..H13-13, H15-14, H15-16).
    static var spillDirectoryForTesting: URL?
    static var spillFileReaderForTesting: ((URL) throws -> Data)?
    static var spillFileWriterForTesting: ((Data, URL) throws -> Void)?
    static var spillFileRemoverForTesting: ((URL) throws -> Void)?
    static var spillDirectoryEnumeratorForTesting: ((URL) throws -> [(url: URL, mtime: Date, size: Int)])?
    static var resourceBudgetProbeForTesting: (() -> Bool)?
    static var confirmOversizedCloseAlertForTesting: ((FeedbackMaterialWindow) -> OversizedCloseChoice)?
    static var confirmSpillRestoreConflictForTesting: ((FeedbackMaterialWindow) -> SpillRestoreConflictChoice)?
    static var choosePlainTextSlotForTesting: (([(label: String, defaultFilename: String, text: String)]) -> Int?)?
    static var lastOversizedCloseOfferedPlainTextForTesting = false
    static var lastOversizedCloseOfferedZIPForTesting = false
    enum OversizedCloseChoice { case keepOpen, saveZIP, savePlainText, discardAndClose }
    enum SpillRestoreConflictChoice { case keepBoth, useRestored, keepCurrent }

    private static var spillDirectory: URL {
        spillDirectoryForTesting
            ?? SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("FeedbackMaterialSpill", isDirectory: true)
    }

    private static func spillFileURL(for id: UUID) -> URL {
        spillDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    /// Distinct secondary spill filename used when `id`'s primary spill file is currently unreadable
    /// or conflicting so closing with >24 MiB of new edits never destroys the protected original copy (H14-01, H15-05).
    private static func secondarySpillFileURL(for id: UUID) -> URL {
        spillDirectory.appendingPathComponent("\(id.uuidString).new-draft.json")
    }

    private static func spillFilename(for id: UUID, slot: SpillSlotKind) -> String {
        switch slot {
        case .primary: return "\(id.uuidString).json"
        case .secondary: return "\(id.uuidString).new-draft.json"
        }
    }

    private static func hasProtectedSpill(for id: UUID) -> Bool {
        !(spillProtectionByIncident[id]?.protectedSlots.isEmpty ?? true)
    }

    /// Captures an immutable snapshot of protected filenames and verified exact `(slot, stateVersion)`
    /// backups on the main thread BEFORE dispatching quota checks to `spillIOQueue` (H15-06, H15-16).
    private static func captureQuotaRedundancySnapshot(
        writingIncidentID: UUID,
        preserveProtectedPrimary: Bool
    ) -> QuotaRedundancySnapshot {
        var protectedFilenames: Set<String> = []
        for (incID, record) in spillProtectionByIncident {
            for slot in record.protectedSlots {
                protectedFilenames.insert(spillFilename(for: incID, slot: slot))
            }
        }
        if preserveProtectedPrimary {
            protectedFilenames.insert(spillFilename(for: writingIncidentID, slot: .primary))
        }

        var backedVersionByFilename: [String: UUID] = [:]
        // Only a verified exact `stateVersion` backed in RAM (without conflicting/unreadable protection)
        // or adopted by a live open editor qualifies as a duplicate copy (H15-06).
        for (incID, state) in preservedStates {
            guard let version = state.stateVersion else { continue }
            let primaryName = spillFilename(for: incID, slot: .primary)
            if !protectedFilenames.contains(primaryName) {
                backedVersionByFilename[primaryName] = version
            }
        }
        for (incID, adoptedBySlot) in activeEditorAdoptedSlotVersions where retained[incID] != nil {
            for (slot, version) in adoptedBySlot {
                let name = spillFilename(for: incID, slot: slot)
                if !protectedFilenames.contains(name) {
                    backedVersionByFilename[name] = version
                }
            }
        }
        return QuotaRedundancySnapshot(
            protectedFilenames: protectedFilenames,
            backedVersionByFilename: backedVersionByFilename
        )
    }

    /// Transactionally encodes, validates budget, and writes `state` on `spillIOQueue` without EVER
    /// deleting another incident's sole, unreadable, unadopted, or conflicting draft (H13-13, H14-01, H14-02, H15-06).
    private static func writeSpillStateOnWorker(
        _ state: PreservedMaterialState,
        for id: UUID,
        preserveProtectedPrimary: Bool,
        dir: URL,
        maxEntryBytes: Int,
        maxTotalBytes: Int,
        redundancy: QuotaRedundancySnapshot,
        reader: ((URL) throws -> Data)?,
        writer: ((Data, URL) throws -> Void)?,
        remover: ((URL) throws -> Void)?,
        enumerator: ((URL) throws -> [(url: URL, mtime: Date, size: Int)])?
    ) -> Bool {
        guard state.approximateByteSize <= maxEntryBytes else { return false }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(state)
            guard data.count <= maxTotalBytes else { return false }

            let target = preserveProtectedPrimary
                ? dir.appendingPathComponent(spillFilename(for: id, slot: .secondary))
                : dir.appendingPathComponent(spillFilename(for: id, slot: .primary))
            let targetName = target.lastPathComponent
            let entries: [(url: URL, mtime: Date, size: Int)]
            if let enumerator {
                entries = try enumerator(dir)
            } else {
                let files = try FileManager.default.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
                )
                var collected: [(url: URL, mtime: Date, size: Int)] = []
                for file in files where file.pathExtension == "json" {
                    let vals = try file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard vals.isRegularFile == true, vals.isSymbolicLink != true else { continue }
                    guard let sz = vals.fileSize, sz >= 0 else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    collected.append((file, vals.contentModificationDate ?? .distantPast, sz))
                }
                entries = collected
            }

            let otherEntries = entries.filter { $0.url.lastPathComponent != targetName }
            var soleCopyBytes = 0
            var disposableEntries: [(url: URL, mtime: Date, size: Int)] = []
            for entry in otherEntries {
                let name = entry.url.lastPathComponent
                if redundancy.protectedFilenames.contains(name) {
                    soleCopyBytes += entry.size
                    continue
                }
                if let expectedVersion = redundancy.backedVersionByFilename[name] {
                    // Verify on-disk exact `stateVersion` matches the live adopted/RAM copy before
                    // ever classifying this file as disposable (H15-06).
                    let verifiedDuplicate: Bool = {
                        do {
                            let fileData: Data
                            if let reader {
                                fileData = try reader(entry.url)
                            } else {
                                fileData = try BoundedFileReader.read(entry.url, maxBytes: maxTotalBytes, rejectSymlink: true)
                            }
                            let decoded = try JSONDecoder().decode(PreservedMaterialState.self, from: fileData)
                            return decoded.stateVersion == expectedVersion
                        } catch {
                            return false
                        }
                    }()
                    if verifiedDuplicate {
                        disposableEntries.append(entry)
                    } else {
                        soleCopyBytes += entry.size
                    }
                } else {
                    soleCopyBytes += entry.size
                }
            }

            // Never delete another incident's sole/unreadable/unadopted/conflicting copy to make room;
            // fail closed so the new window stays open and offers export (H14-02, H15-06).
            guard soleCopyBytes + data.count <= maxTotalBytes else {
                return false
            }

            let totalBeforeWrite = soleCopyBytes + disposableEntries.reduce(0) { $0 + $1.size } + data.count
            // Stage and publish replacement FIRST so a write error NEVER deletes any prior file (H14-02).
            if let writer {
                try writer(data, target)
            } else {
                try PrivateFileWriter.writeAtomic(data, to: target)
            }

            // Only AFTER successful atomic publication, reclaim verified disposable duplicates if over budget.
            if totalBeforeWrite > maxTotalBytes {
                var remainingTotal = totalBeforeWrite
                let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
                for entry in disposableEntries.sorted(by: { $0.mtime < $1.mtime }) {
                    guard remainingTotal > maxTotalBytes else { break }
                    do {
                        try effectiveRemover(entry.url)
                        remainingTotal -= entry.size
                    } catch {
                        continue
                    }
                }
                if remainingTotal > maxTotalBytes {
                    try? FileManager.default.removeItem(at: target)
                    return false
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// Loads an existing spill file WITHOUT deleting it up front so a transient read or decode
    /// failure never destroys the sole saved copy of oversized user edits (H13-01, H15-16).
    private static func loadSpillStateOnWorker(
        at file: URL,
        maxTotalBytes: Int,
        reader: ((URL) throws -> Data)?
    ) -> SpillLoadOutcome {
        var st = stat()
        let exists = file.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        if !exists && errno == ENOENT {
            return .absent
        }
        do {
            let data: Data
            if let reader {
                data = try reader(file)
            } else {
                data = try BoundedFileReader.read(file, maxBytes: maxTotalBytes, rejectSymlink: true)
            }
            let state = try JSONDecoder().decode(PreservedMaterialState.self, from: data)
            return .restored(state, fileURL: file)
        } catch {
            return .unreadable(error, fileURL: file)
        }
    }

    static var totalPreservedInMemoryBytesForTesting: Int {
        preservedStates.values.reduce(0) { $0 + $1.approximateByteSize }
    }

    static var preservedInMemoryIncidentIDsForTesting: [UUID] {
        preservedOrder
    }

    static func clearPreservedStatesForTesting() {
        preservedStates.removeAll()
        preservedOrder.removeAll()
        spillProtectionByIncident.removeAll()
        activeEditorAdoptedSlotVersions.removeAll()
    }

    let draft: IncidentDraft
    /// Explicit material handoff stays on the review panel (`review: true`).
    var reportHandler: (IncidentDraft) -> Void = { ErrorFeedback.report($0, review: true) }
    /// One-action contextual route for material-handling failures (`review: false`, with fallback editor on launch failure, H11-19).
    var failureReportHandler: ((IncidentDraft, Bool) -> Void)?
    var compressorURL = URL(fileURLWithPath: "/usr/bin/ditto")
    /// Injectable provider for live parent general-draft synchronization (H10-02).
    var liveParentDraftProvider: ((UUID) -> IncidentDraft?)?
    /// Injectable ZIP writer hook for deterministic H11-02 destination-commit ordering tests.
    var zipWriterForTesting: ((FeedbackReproduction.Package, URL, @escaping () -> Bool, @escaping () -> Bool) throws -> Void)?
    /// Injectable ZIP writer hook returning the exact staged archive digest (H12-14).
    var zipWriterWithDigestForTesting: ((FeedbackReproduction.Package, URL, @escaping () -> Bool, @escaping () -> Bool) throws -> String)?
    /// Injectable Finder revealer hook for deterministic H11-02 Show ZIP verification tests.
    var fileRevealerForTesting: ((URL) -> Void)?
    /// Injectable destination & file writer hooks for plain-text Save As recovery (H13-12).
    var savePlainTextDestinationProviderForTesting: (() -> URL?)?
    var plainTextFileWriterForTesting: ((String, URL) throws -> Void)?
    /// Injectable hook observing detached confirmed ZIP save failures after window closure (H14-13).
    var detachedZIPSaveFailurePresenterForTesting: ((ErrorIncident, URL, Error, @escaping () -> Void) -> Void)?

    private let source = NSTextView()
    private let mode = NSPopUpButton()
    private let disclosureLabel = NSTextField(wrappingLabelWithString: "")
    private let chooseDocumentButton = NSButton(title: "", target: nil, action: nil)
    private let chooseResourcesButton = NSButton(title: "", target: nil, action: nil)
    private let removeResourcesButton = NSButton(title: "", target: nil, action: nil)
    private let instructionsLabel = NSTextField(wrappingLabelWithString: "")
    private let include = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
    private let saveButton = NSButton(title: ErrorFeedback.text("Save Reproduction ZIP…"), target: nil, action: nil)
    private let showZIPButton = NSButton(title: ErrorFeedback.text("Show ZIP in Finder"), target: nil, action: nil)
    private let openPageButton = NSButton(title: ErrorFeedback.text("Open Feedback Page"), target: nil, action: nil)
    private let restoreDocumentButton = NSButton(title: ErrorFeedback.text("Restore Previous Document"), target: nil, action: nil)
    private let switchAlternateSnapshotButton = NSButton(title: ErrorFeedback.text("Switch Saved Draft"), target: nil, action: nil)
    /// Independent persistent spill-recovery banner & controls kept completely separate from
    /// transient `failureControlsStack` so `clearOperationFailure()` never hides spill retry or
    /// its original incident report controls (H15-15).
    private let spillRecoveryLabel = NSTextField(wrappingLabelWithString: "")
    private let spillRecoveryDisclosureLabel = NSTextField(wrappingLabelWithString: "")
    private let includeSpillFailureDiagnosticsCheckbox = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
    private let retrySpillRestoreButton = NSButton(title: ErrorFeedback.text("Try Again"), target: nil, action: nil)
    private let reportSpillFailureButton = NSButton(title: ErrorFeedback.text("Report This Problem"), target: nil, action: nil)
    private let reviewSpillFailureButton = NSButton(title: ErrorFeedback.text("Review Feedback…"), target: nil, action: nil)
    private let spillRecoveryControlsStack = NSStackView()
    private var spillRecoveryBanner: FeedbackStatusBanner?
    private var spillRecoveryIncident: ErrorIncident?
    private var spillRecoveryDraft: IncidentDraft?
    private let failureControlsStack = NSStackView()
    private let failureDisclosureLabel = NSTextField(wrappingLabelWithString: "")
    private let includeFailureDiagnosticsCheckbox = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
    private let reportFailureButton = NSButton(title: ErrorFeedback.text("Report This Problem"), target: nil, action: nil)
    private let reviewFailureButton = NSButton(title: ErrorFeedback.text("Review Feedback…"), target: nil, action: nil)
    private let status = ObservedStatusLabel(wrappingLabelWithString: "")
    private var statusBanner: FeedbackStatusBanner?
    private let files = NSTextField(wrappingLabelWithString: "")
    private var currentStatusKind: StatusMessageKind = .none
    private var lastFailureIncident: ErrorIncident?
    private var lastFailureDraft: IncidentDraft?
    private var hasProtectedUnreadableSpill = false
    private var hasSpillConflict = false
    private var pendingPrimarySpillConflictState: PreservedMaterialState?
    private var pendingSecondarySpillConflictState: PreservedMaterialState?
    private var isSpillRestoreInFlight = false
    private var isSpillSaveInFlight = false
    private var spillRestoreToken: UInt64 = 0
    private var materialEditRevisionAtUnreadableLoad: UInt64 = 0
    private var pendingCloseDisposition: PendingCloseDisposition = .none
    private var operationFailureRevision: UInt64 = 0
    private var plainTextSaveAttemptID: UInt64 = 0
    private(set) var packageURL: URL?
    private var packageDigestSHA256: String?
    private var packageSelectionRevision: UInt64 = 0
    private var sampleSlot: MaterialSlot
    private var documentSlot: MaterialSlot?
    private var previousDocumentSlot: MaterialSlot?
    private var alternateSnapshot: RetainedConflictSnapshot?
    private var activeModeIndex = 0
    /// Cancellable pre-confirmation preparation arbiter (cancelled on close/edit); confirmed
    /// post-Save-Panel file writes run to completion independently via `DestinationPublicationQueue` (H14-13).
    private var prepareZIPArbiter: ZIPCommitArbiter?
    private var zipCommitArbiter: ZIPCommitArbiter?
    private var zipOperationRevision: UInt64 = 0
    private var resourceSelectionRevision: UInt64 = 0
    private var handoffRevision: UInt64 = 0
    private var languageCancellable: AnyCancellable?
    private final class FlippedDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    /// Computes initial and minimum window sizes that always fit inside short displays (e.g. 720pt height)
    /// while leaving the full form reachable inside an outer scroll container (H8-29).
    static func fittedWindowGeometry(forVisibleFrame visibleFrame: NSRect) -> (initialSize: NSSize, minSize: NSSize) {
        let maxW = max(520, floor(visibleFrame.width - 40))
        let maxH = max(440, floor(visibleFrame.height - 40))
        let minW = min(640, maxW)
        let minH = min(480, maxH)
        let initW = min(780, maxW)
        let initH = min(780, maxH)
        return (
            initialSize: NSSize(width: max(initW, minW), height: max(initH, minH)),
            minSize: NSSize(width: minW, height: minH)
        )
    }

    private var isChoosingDocument = false
    private var activeDocumentChooseToken: UInt64 = 0
    private var busyDocumentStatusToken: UInt64?
    private var isClosed = false
    /// Test hook to simulate slow async document reads in `chooseDocument` (H6-05).
    var documentReaderForTesting: ((URL) throws -> FeedbackReproduction.Snapshot)?

    private var activeSlot: MaterialSlot? {
        if activeModeIndex == 1 { return documentSlot }
        return sampleSlot
    }

    var currentResourcesForTesting: [URL] { activeSlot?.resources ?? [] }
    var sampleTextForTesting: String { sampleSlot.text }
    var documentTextForTesting: String? { documentSlot?.text }
    var previousDocumentTextForTesting: String? { previousDocumentSlot?.text }
    var alternateSnapshotForTesting: RetainedConflictSnapshot? { alternateSnapshot }
    var hasAlternateSnapshotForTesting: Bool { alternateSnapshot != nil }
    func switchToAlternateSnapshotForTesting() { switchAlternateSnapshot() }
    var editorTextForTesting: String { source.string }
    var includeDiagnosticsStateForTesting: Bool { include.state == .on }
    var statusTextForTesting: String { status.stringValue }
    var statusBannerToneForTesting: FeedbackStatusBanner.Tone? { statusBanner?.currentTone }
    var hasProtectedUnreadableSpillForTesting: Bool { hasProtectedUnreadableSpill }
    var hasSpillConflictForTesting: Bool { hasSpillConflict }
    var isSpillRestoreInFlightForTesting: Bool { isSpillRestoreInFlight }
    var isSpillSaveInFlightForTesting: Bool { isSpillSaveInFlight }
    var isClosedForTesting: Bool { isClosed }
    var isSpillRecoveryEffectivelyVisibleForTesting: Bool {
        guard !retrySpillRestoreButton.isHidden, let banner = spillRecoveryBanner, !banner.isHidden else { return false }
        var cur: NSView? = retrySpillRestoreButton
        while let view = cur {
            if view.isHidden { return false }
            cur = view.superview
        }
        return true
    }
    var spillRecoveryIncidentForTesting: ErrorIncident? { spillRecoveryIncident }
    func clickRetrySpillRestoreForTesting() { retrySpillRestore() }
    func savePlainTextDraftForTesting(completion: ((Bool) -> Void)? = nil) { savePlainTextDraft(completion: completion) }
    var isSaveEnabledForTesting: Bool { saveButton.isEnabled }
    var isShowZIPEnabledForTesting: Bool { showZIPButton.isEnabled }
    var isOpenPageEnabledForTesting: Bool { openPageButton.isEnabled }
    var isChoosingDocumentForTesting: Bool { isChoosingDocument }
    var canRestorePreviousDocumentForTesting: Bool { !restoreDocumentButton.isHidden && previousDocumentSlot != nil }
    var isReportFailureVisibleForTesting: Bool {
        (!failureControlsStack.isHidden && lastFailureIncident != nil)
            || isSpillRecoveryEffectivelyVisibleForTesting
    }
    var lastFailureIncidentForTesting: ErrorIncident? { lastFailureIncident ?? spillRecoveryIncident }
    var lastFailureDraftForTesting: IncidentDraft? { lastFailureDraft ?? spillRecoveryDraft }
    var packageURLForTesting: URL? { packageURL }
    var resourceSelectionRevisionForTesting: UInt64 { resourceSelectionRevision }
    func setSourceTextForTesting(_ text: String) {
        source.string = text
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
    }
    func recordOperationFailureForTesting(_ incident: ErrorIncident) {
        recordOperationFailure(incident)
    }
    static func registerRetainedForTesting(_ controller: FeedbackMaterialWindow) {
        retained[controller.draft.incident.id] = controller
    }
    func clickReportFailureForTesting() { reportLastFailure() }
    func clickReviewFailureForTesting() { reviewLastFailure() }
    func clickShowZIPForTesting() { showZIP() }
    func setFailureDiagnosticsIncludedForTesting(_ enabled: Bool) {
        includeFailureDiagnosticsCheckbox.state = enabled ? .on : .off
        toggleFailureDiagnostics()
    }
    static var retainedCountForTesting: Int { retained.count }
    static var preservedStateCountForTesting: Int { preservedStates.count }
    static var preservedTotalBytesForTesting: Int {
        preservedStates.values.reduce(0) { $0 + $1.approximateByteSize }
    }
    static func resetRetainedAndPreservedForTesting() {
        retained.removeAll()
        preservedStates.removeAll()
        preservedOrder.removeAll()
        spillProtectionByIncident.removeAll()
        activeEditorAdoptedSlotVersions.removeAll()
    }

    private func setStatus(_ kind: StatusMessageKind) {
        currentStatusKind = kind
        switch kind {
        case .none:
            status.stringValue = ""
        case .preparingDocument:
            status.stringValue = ErrorFeedback.text("Preparing current document…")
        case .key(let key, _):
            status.stringValue = ErrorFeedback.text(key)
        case .literal(let text, _):
            status.stringValue = text
        }
        syncStatusBannerTone()
    }

    private func syncStatusBannerTone() {
        guard let banner = statusBanner else { return }
        banner.isHidden = status.stringValue.isEmpty && failureControlsStack.isHidden
        guard !banner.isHidden else { return }
        if !failureControlsStack.isHidden {
            banner.applyTone(.error)
            return
        }
        switch currentStatusKind {
        case .none:
            banner.applyTone(.info)
        case .preparingDocument:
            banner.applyTone(.info)
        case .key(_, let tone), .literal(_, let tone):
            banner.applyTone(tone)
        }
    }

    /// Re-applies localized titles, controls, accessibility labels, status text, and layout direction
    /// when the app's UI language changes (H11-37).
    func applyLocalization() {
        window?.title = ErrorFeedback.text("Attach Reproduction Materials…")
        let lang = ErrorFeedback.preferenceProvider().uiLanguage
        window?.contentView?.userInterfaceLayoutDirection = InterfaceLayoutDirection.appKit(for: lang)
        disclosureLabel.stringValue = ErrorFeedback.text("Choose a sample or the complete document. Contents and selected resources may be public on GitHub. Review them before attaching. Creating a ZIP does not upload it.")
        let selectedMode = mode.indexOfSelectedItem
        mode.removeAllItems()
        mode.addItems(withTitles: [ErrorFeedback.text("Failed fragment"), ErrorFeedback.text("Complete document")])
        mode.selectItem(at: max(0, min(selectedMode, 1)))
        chooseDocumentButton.title = ErrorFeedback.text("Choose Document…")
        restoreDocumentButton.title = ErrorFeedback.text("Restore Previous Document")
        switchAlternateSnapshotButton.title = ErrorFeedback.text("Switch Saved Draft")
        retrySpillRestoreButton.title = ErrorFeedback.text(hasSpillConflict && !hasProtectedUnreadableSpill ? "Resolve Drafts…" : "Try Again")
        spillRecoveryDisclosureLabel.stringValue = ErrorFeedback.disclosure
        includeSpillFailureDiagnosticsCheckbox.title = ErrorFeedback.text("Include diagnostics")
        reportSpillFailureButton.title = ErrorFeedback.text("Report This Problem")
        reviewSpillFailureButton.title = ErrorFeedback.text("Review Feedback…")
        source.setAccessibilityLabel(ErrorFeedback.text("Reproduction content"))
        include.title = ErrorFeedback.text("Include diagnostics")
        chooseResourcesButton.title = ErrorFeedback.text("Choose Referenced Resources…")
        removeResourcesButton.title = ErrorFeedback.text("Remove Resources")
        failureDisclosureLabel.stringValue = ErrorFeedback.disclosure
        includeFailureDiagnosticsCheckbox.title = ErrorFeedback.text("Include diagnostics")
        reportFailureButton.title = ErrorFeedback.text("Report This Problem")
        reviewFailureButton.title = ErrorFeedback.text("Review Feedback…")
        saveButton.title = ErrorFeedback.text("Save Reproduction ZIP…")
        showZIPButton.title = ErrorFeedback.text("Show ZIP in Finder")
        openPageButton.title = ErrorFeedback.text("Open Feedback Page")
        instructionsLabel.stringValue = ErrorFeedback.text("Click Open Feedback Page to review your document in the feedback dialog, then upload it to FluxMarkdown’s attachment service before continuing to GitHub.")
        updateFiles()
        setStatus(currentStatusKind)
        syncSpillRecoveryVisibility()
    }

    /// Synchronizes an already-open materials window immediately when its parent general report edits
    /// notes, redacts diagnostics, or toggles diagnostics off (H10-02).
    static func syncLiveParentDraftIfOpen(_ snapshot: IncidentDraft) {
        retained[snapshot.incident.id]?.sync(from: snapshot)
    }

    private func currentPreservedStateSnapshot(version: UUID = UUID()) -> PreservedMaterialState {
        commitCurrentEditorText()
        return PreservedMaterialState(
            stateVersion: version,
            sampleSlot: sampleSlot,
            documentSlot: documentSlot,
            previousDocumentSlot: previousDocumentSlot,
            activeModeIndex: activeModeIndex,
            includeDiagnostics: draft.includeDiagnostics,
            diagnosticsEditRevision: draft.diagnosticsEditRevision,
            diagnosticsContentRevision: draft.diagnosticsContentRevision,
            explicitDiagnosticsChoice: draft.explicitDiagnosticsChoice,
            customDiagnostics: draft.customDiagnostics,
            notes: draft.notes,
            textEditRevision: draft.textEditRevision,
            alternateSnapshot: alternateSnapshot
        )
    }

    private static func storePreservedStateInMemory(_ state: PreservedMaterialState, for id: UUID) {
        let incomingBytes = state.approximateByteSize
        Self.preservedStates.removeValue(forKey: id)
        Self.preservedOrder.removeAll { $0 == id }
        var existingBytes = Self.preservedStates.values.reduce(0) { $0 + $1.approximateByteSize }
        while !Self.preservedOrder.isEmpty && (Self.preservedOrder.count >= Self.maxPreservedEntryCount || existingBytes + incomingBytes > Self.maxPreservedByteBudget) {
            let evicted = Self.preservedOrder.removeFirst()
            if let removed = Self.preservedStates.removeValue(forKey: evicted) {
                existingBytes -= removed.approximateByteSize
            }
        }
        Self.preservedStates[id] = state
        Self.preservedOrder.append(id)
    }

    private static func scheduleRemoveSpillFilesAsync(for id: UUID, primary: Bool, secondary: Bool, dir: URL) {
        let primaryURL = dir.appendingPathComponent(spillFilename(for: id, slot: .primary))
        let secondaryURL = dir.appendingPathComponent(spillFilename(for: id, slot: .secondary))
        let remover = Self.spillFileRemoverForTesting ?? { try FileManager.default.removeItem(at: $0) }
        Self.spillIOQueue.async {
            if primary { try? remover(primaryURL) }
            if secondary { try? remover(secondaryURL) }
        }
    }

    /// Enforces the 24 MiB in-memory archive ceiling BEFORE inserting so a single oversized closed
    /// window (>24 MiB) never exceeds the byte budget OR evicts earlier recoverable drafts (H12-13).
    /// Oversized states spill asynchronously on `spillIOQueue` without blocking the main thread (H15-16).
    /// Protected unreadable/conflicting disk spills are NEVER silently removed when closing a smaller
    /// fallback window (H13-01, H14-01, H15-04, H15-05).
    private func preserveSlotsAsyncOnClose() {
        let id = draft.incident.id
        let state = currentPreservedStateSnapshot()
        let incomingBytes = state.approximateByteSize
        let protectPrimary = hasProtectedUnreadableSpill || hasSpillConflict || Self.hasProtectedSpill(for: id)
        let dir = Self.spillDirectory
        if incomingBytes > Self.maxPreservedByteBudget {
            Self.preservedStates.removeValue(forKey: id)
            Self.preservedOrder.removeAll { $0 == id }
            let redundancy = Self.captureQuotaRedundancySnapshot(writingIncidentID: id, preserveProtectedPrimary: protectPrimary)
            let maxEntry = Self.maxSpillEntryBytes
            let maxTotal = Self.maxSpillTotalBytes
            let reader = Self.spillFileReaderForTesting
            let writer = Self.spillFileWriterForTesting
            let remover = Self.spillFileRemoverForTesting
            let enumerator = Self.spillDirectoryEnumeratorForTesting
            Self.spillIOQueue.async {
                let wrote = Self.writeSpillStateOnWorker(
                    state,
                    for: id,
                    preserveProtectedPrimary: protectPrimary,
                    dir: dir,
                    maxEntryBytes: maxEntry,
                    maxTotalBytes: maxTotal,
                    redundancy: redundancy,
                    reader: reader,
                    writer: writer,
                    remover: remover,
                    enumerator: enumerator
                )
                if wrote && !protectPrimary {
                    let secURL = dir.appendingPathComponent(Self.spillFilename(for: id, slot: .secondary))
                    let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
                    try? effectiveRemover(secURL)
                }
            }
            return
        }
        Self.storePreservedStateInMemory(state, for: id)
        if !protectPrimary {
            Self.scheduleRemoveSpillFilesAsync(for: id, primary: true, secondary: true, dir: dir)
        }
    }

    static func show(_ draft: IncidentDraft) {
        let shouldPresent = !FeedbackPanelStyle.isRunningUnderXCTest
        if let existing = retained[draft.incident.id] {
            existing.isClosed = false
            existing.applyLocalization()
            existing.sync(from: draft)
            if shouldPresent {
                existing.showWindow(nil)
                NSApp.activate(ignoringOtherApps: true)
                existing.window?.makeKeyAndOrderFront(nil)
            }
            return
        }
        // Prune all already-closed controllers before inserting a new one (H11-20).
        let closedKeys = retained.compactMap { (key, controller) -> UUID? in
            (controller.isClosed && controller.window?.isVisible != true && controller.window?.isMiniaturized != true) ? key : nil
        }
        for key in closedKeys {
            retained[key]?.preserveSlotsAsyncOnClose()
            retained.removeValue(forKey: key)
        }
        let controller = FeedbackMaterialWindow(draft)
        retained[draft.incident.id] = controller
        if shouldPresent {
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.makeKeyAndOrderFront(nil)
        }
    }

    init(_ draft: IncidentDraft) {
        self.draft = draft
        self.handoffRevision = draft.materialRevision
        let id = draft.incident.id
        let restoredFromMemory = Self.preservedStates[id]
        if let preserved = restoredFromMemory {
            self.sampleSlot = preserved.sampleSlot
            self.documentSlot = preserved.documentSlot
            self.previousDocumentSlot = preserved.previousDocumentSlot
            self.alternateSnapshot = preserved.alternateSnapshot
            self.activeModeIndex = preserved.activeModeIndex
            if preserved.diagnosticsEditRevision > draft.diagnosticsEditRevision {
                draft.includeDiagnostics = preserved.includeDiagnostics
                draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
                draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
            }
            if preserved.diagnosticsContentRevision > draft.diagnosticsContentRevision {
                draft.customDiagnostics = preserved.customDiagnostics
                draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
            }
            if preserved.textEditRevision > draft.textEditRevision {
                draft.notes = preserved.notes
                draft.textEditRevision = preserved.textEditRevision
            }
        } else {
            self.sampleSlot = MaterialSlot(
                text: draft.materialContext?.sample ?? "",
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "sample.md",
                resources: []
            )
            if let doc = draft.materialContext?.document {
                self.documentSlot = MaterialSlot(
                    text: doc,
                    originalURL: draft.materialContext?.originalURL,
                    provenance: draft.materialContext?.provenance ?? "captured-render-input",
                    displayName: draft.materialContext?.displayName ?? draft.materialContext?.originalURL?.lastPathComponent ?? "document.md",
                    resources: draft.attachmentResources
                )
                self.activeModeIndex = (draft.materialContext?.mode == "sample") ? 0 : 1
            } else {
                self.documentSlot = nil
                self.activeModeIndex = 0
            }
            self.alternateSnapshot = nil
        }

        // Reconcile immediately with independent cross-lifetime spill protection so reopening a
        // RAM-restored fallback NEVER drops protection on an unreadable/conflicting disk spill (H15-04).
        if let record = Self.spillProtectionByIncident[id], !record.protectedSlots.isEmpty {
            self.hasProtectedUnreadableSpill = true
        }

        let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let geometry = Self.fittedWindowGeometry(forVisibleFrame: visibleFrame)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: geometry.initialSize),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.delegate = self
        window.minSize = geometry.minSize
        window.title = ErrorFeedback.text("Attach Reproduction Materials…")
        window.isReleasedWhenClosed = false
        window.contentView = FeedbackCanvasView(frame: NSRect(origin: .zero, size: geometry.initialSize))

        // MARK: Pinned Header
        let headerSurface = FeedbackSurfaceCard(variant: .headerWash, cornerRadius: 0)
        headerSurface.translatesAutoresizingMaskIntoConstraints = false
        let iconBadge = FeedbackIconBadge(symbolName: "doc.zipper", fallbacks: ["doc.text.fill", "paperclip"], tint: .controlAccentColor, size: 36)
        disclosureLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        disclosureLabel.textColor = .secondaryLabelColor
        disclosureLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let headerRow = NSStackView(views: [iconBadge, disclosureLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 12
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerSurface.addSubview(headerRow)
        let headerSeparator = FeedbackPanelStyle.makeHairlineSeparator()

        let outerScroll = NSScrollView()
        outerScroll.hasVerticalScroller = true
        outerScroll.hasHorizontalScroller = false
        outerScroll.autohidesScrollers = true
        outerScroll.scrollerStyle = .overlay
        outerScroll.drawsBackground = false
        outerScroll.borderType = .noBorder
        outerScroll.translatesAutoresizingMaskIntoConstraints = false

        let documentContainer = FlippedDocumentView()
        documentContainer.translatesAutoresizingMaskIntoConstraints = false
        outerScroll.documentView = documentContainer

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = FeedbackPanelStyle.sectionSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Card 1: Material Mode & Editor
        let editorCard = FeedbackSurfaceCard(variant: .card)
        editorCard.translatesAutoresizingMaskIntoConstraints = false
        let editorStack = NSStackView()
        editorStack.orientation = .vertical
        editorStack.alignment = .leading
        editorStack.spacing = 10
        editorStack.translatesAutoresizingMaskIntoConstraints = false

        mode.addItems(withTitles: [ErrorFeedback.text("Failed fragment"), ErrorFeedback.text("Complete document")])
        mode.target = self; mode.action = #selector(changeMaterialMode)
        mode.selectItem(at: activeModeIndex)
        FeedbackPanelStyle.styleSecondaryButton(chooseDocumentButton, symbolName: "doc.badge.plus", fallbacks: ["folder"])
        chooseDocumentButton.target = self; chooseDocumentButton.action = #selector(chooseDocument)
        FeedbackPanelStyle.styleSecondaryButton(restoreDocumentButton, symbolName: "arrow.uturn.backward")
        restoreDocumentButton.target = self; restoreDocumentButton.action = #selector(restorePreviousDocument)
        restoreDocumentButton.isHidden = true
        FeedbackPanelStyle.styleSecondaryButton(switchAlternateSnapshotButton, symbolName: "arrow.left.arrow.right")
        switchAlternateSnapshotButton.target = self; switchAlternateSnapshotButton.action = #selector(switchAlternateSnapshot)
        switchAlternateSnapshotButton.isHidden = (alternateSnapshot == nil)
        let modeSpacer = NSView()
        modeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let toolbarRow = NSStackView(views: [mode, modeSpacer, switchAlternateSnapshotButton, restoreDocumentButton, chooseDocumentButton])
        toolbarRow.orientation = .horizontal
        toolbarRow.alignment = .centerY
        toolbarRow.spacing = 8
        toolbarRow.translatesAutoresizingMaskIntoConstraints = false
        editorStack.addArrangedSubview(toolbarRow)

        let editorBox = FeedbackTextEditorBox(
            textView: source,
            minHeight: 160,
            preferredHeight: 230,
            font: .monospacedSystemFont(ofSize: 12, weight: .regular),
            lineSpacing: 2.5,
            editable: true
        )
        source.delegate = self
        source.string = activeSlot?.text ?? ""
        editorStack.addArrangedSubview(editorBox)
        editorCard.addSubview(editorStack)
        stack.addArrangedSubview(editorCard)

        // Card 2: Resources & Diagnostics Options
        let optionsCard = FeedbackSurfaceCard(variant: .card)
        optionsCard.translatesAutoresizingMaskIntoConstraints = false
        let optionsStack = NSStackView()
        optionsStack.orientation = .vertical
        optionsStack.alignment = .leading
        optionsStack.spacing = 10
        optionsStack.translatesAutoresizingMaskIntoConstraints = false

        include.font = .systemFont(ofSize: 12.5, weight: .medium)
        include.target = self; include.action = #selector(toggleIncludeDiagnostics)
        include.state = draft.includeDiagnostics ? .on : .off
        optionsStack.addArrangedSubview(include)
        let optionsDivider = FeedbackPanelStyle.makeHairlineSeparator()
        optionsStack.addArrangedSubview(optionsDivider)

        FeedbackPanelStyle.styleSecondaryButton(chooseResourcesButton, symbolName: "photo.on.rectangle.angled", fallbacks: ["paperclip"])
        chooseResourcesButton.target = self; chooseResourcesButton.action = #selector(chooseResources)
        FeedbackPanelStyle.styleSecondaryButton(removeResourcesButton, symbolName: "trash", destructive: true)
        removeResourcesButton.target = self; removeResourcesButton.action = #selector(removeResources)
        let resourceActions = NSStackView(views: [chooseResourcesButton, removeResourcesButton])
        resourceActions.orientation = .horizontal
        resourceActions.alignment = .centerY
        resourceActions.spacing = 8
        optionsStack.addArrangedSubview(resourceActions)

        files.font = .systemFont(ofSize: 11.5, weight: .regular)
        files.textColor = .secondaryLabelColor
        files.isSelectable = true
        optionsStack.addArrangedSubview(files)

        instructionsLabel.font = .systemFont(ofSize: 11, weight: .regular)
        instructionsLabel.textColor = .secondaryLabelColor
        optionsStack.addArrangedSubview(instructionsLabel)
        optionsCard.addSubview(optionsStack)
        stack.addArrangedSubview(optionsCard)

        // Semantic Status Banner + Embedded Material Failure Controls (transient operations only)
        failureControlsStack.orientation = .vertical
        failureControlsStack.alignment = .leading
        failureControlsStack.spacing = 8
        failureDisclosureLabel.font = .systemFont(ofSize: 11, weight: .regular)
        failureDisclosureLabel.textColor = .secondaryLabelColor
        includeFailureDiagnosticsCheckbox.target = self
        includeFailureDiagnosticsCheckbox.action = #selector(toggleFailureDiagnostics)
        includeFailureDiagnosticsCheckbox.state = .on
        FeedbackPanelStyle.styleSecondaryButton(reportFailureButton, symbolName: "exclamationmark.bubble", fallbacks: ["exclamationmark.triangle"])
        reportFailureButton.target = self
        reportFailureButton.action = #selector(reportLastFailure)
        FeedbackPanelStyle.styleSecondaryButton(reviewFailureButton, symbolName: "doc.text.magnifyingglass", fallbacks: ["eye"])
        reviewFailureButton.target = self
        reviewFailureButton.action = #selector(reviewLastFailure)
        let failureButtonsRow = NSStackView(views: [reportFailureButton, reviewFailureButton])
        failureButtonsRow.spacing = 8
        failureControlsStack.addArrangedSubview(failureDisclosureLabel)
        failureControlsStack.addArrangedSubview(includeFailureDiagnosticsCheckbox)
        failureControlsStack.addArrangedSubview(failureButtonsRow)
        failureControlsStack.isHidden = true

        let banner = FeedbackStatusBanner(statusLabel: status, actionsView: failureControlsStack)
        banner.isHidden = true
        statusBanner = banner
        stack.addArrangedSubview(banner)

        // Independent persistent Spill Recovery Banner so clearing transient resource/ZIP failures
        // NEVER hides the unreadable-draft retry button or its original incident controls (H15-15).
        spillRecoveryControlsStack.orientation = .vertical
        spillRecoveryControlsStack.alignment = .leading
        spillRecoveryControlsStack.spacing = 8
        spillRecoveryDisclosureLabel.font = .systemFont(ofSize: 11, weight: .regular)
        spillRecoveryDisclosureLabel.textColor = .secondaryLabelColor
        includeSpillFailureDiagnosticsCheckbox.target = self
        includeSpillFailureDiagnosticsCheckbox.action = #selector(toggleSpillFailureDiagnostics)
        includeSpillFailureDiagnosticsCheckbox.state = .on
        FeedbackPanelStyle.styleSecondaryButton(retrySpillRestoreButton, symbolName: "arrow.clockwise")
        retrySpillRestoreButton.target = self
        retrySpillRestoreButton.action = #selector(retrySpillRestore)
        FeedbackPanelStyle.styleSecondaryButton(reportSpillFailureButton, symbolName: "exclamationmark.bubble", fallbacks: ["exclamationmark.triangle"])
        reportSpillFailureButton.target = self
        reportSpillFailureButton.action = #selector(reportSpillFailure)
        FeedbackPanelStyle.styleSecondaryButton(reviewSpillFailureButton, symbolName: "doc.text.magnifyingglass", fallbacks: ["eye"])
        reviewSpillFailureButton.target = self
        reviewSpillFailureButton.action = #selector(reviewSpillFailure)
        let spillButtonsRow = NSStackView(views: [retrySpillRestoreButton, reportSpillFailureButton, reviewSpillFailureButton])
        spillButtonsRow.spacing = 8
        spillRecoveryControlsStack.addArrangedSubview(spillRecoveryDisclosureLabel)
        spillRecoveryControlsStack.addArrangedSubview(includeSpillFailureDiagnosticsCheckbox)
        spillRecoveryControlsStack.addArrangedSubview(spillButtonsRow)

        let recoveryBanner = FeedbackStatusBanner(statusLabel: spillRecoveryLabel, actionsView: spillRecoveryControlsStack)
        recoveryBanner.isHidden = true
        spillRecoveryBanner = recoveryBanner
        stack.addArrangedSubview(recoveryBanner)

        status.onStringValueChanged = { [weak self] _ in
            self?.syncStatusBannerTone()
        }

        // MARK: Pinned Footer Action Bar
        let footerSeparator = FeedbackPanelStyle.makeHairlineSeparator()
        let footerSurface = FeedbackSurfaceCard(variant: .footerBar, cornerRadius: 0)
        footerSurface.translatesAutoresizingMaskIntoConstraints = false
        FeedbackPanelStyle.styleSecondaryButton(saveButton, symbolName: "square.and.arrow.down", fallbacks: ["arrow.down.doc"])
        saveButton.target = self; saveButton.action = #selector(saveZIP)
        FeedbackPanelStyle.styleSecondaryButton(showZIPButton, symbolName: "folder")
        showZIPButton.target = self; showZIPButton.action = #selector(showZIP)
        FeedbackPanelStyle.stylePrimaryButton(openPageButton)
        openPageButton.target = self; openPageButton.action = #selector(openPage)
        openPageButton.keyEquivalent = "\r"
        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footerActions = NSStackView(views: [saveButton, showZIPButton, footerSpacer, openPageButton])
        footerActions.orientation = .horizontal
        footerActions.alignment = .centerY
        footerActions.spacing = 10
        footerActions.translatesAutoresizingMaskIntoConstraints = false
        footerSurface.addSubview(footerActions)

        documentContainer.addSubview(stack)
        let rootView = window.contentView!
        rootView.addSubview(outerScroll)
        rootView.addSubview(headerSurface)
        rootView.addSubview(headerSeparator)
        rootView.addSubview(footerSeparator)
        rootView.addSubview(footerSurface)

        let pad = FeedbackPanelStyle.windowHorizontalPadding
        NSLayoutConstraint.activate([
            headerSurface.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            headerSurface.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            headerSurface.topAnchor.constraint(equalTo: rootView.topAnchor),
            headerRow.leadingAnchor.constraint(equalTo: headerSurface.leadingAnchor, constant: pad),
            headerRow.trailingAnchor.constraint(equalTo: headerSurface.trailingAnchor, constant: -pad),
            headerRow.topAnchor.constraint(equalTo: headerSurface.topAnchor, constant: 14),
            headerRow.bottomAnchor.constraint(equalTo: headerSurface.bottomAnchor, constant: -14),

            headerSeparator.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            headerSeparator.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            headerSeparator.topAnchor.constraint(equalTo: headerSurface.bottomAnchor),

            outerScroll.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            outerScroll.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            outerScroll.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor),
            outerScroll.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor),
            documentContainer.widthAnchor.constraint(equalTo: outerScroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: documentContainer.leadingAnchor, constant: pad),
            stack.trailingAnchor.constraint(equalTo: documentContainer.trailingAnchor, constant: -pad),
            stack.topAnchor.constraint(equalTo: documentContainer.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: documentContainer.bottomAnchor, constant: -16),

            editorCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            editorStack.leadingAnchor.constraint(equalTo: editorCard.leadingAnchor, constant: 14),
            editorStack.trailingAnchor.constraint(equalTo: editorCard.trailingAnchor, constant: -14),
            editorStack.topAnchor.constraint(equalTo: editorCard.topAnchor, constant: 12),
            editorStack.bottomAnchor.constraint(equalTo: editorCard.bottomAnchor, constant: -12),
            toolbarRow.widthAnchor.constraint(equalTo: editorStack.widthAnchor),
            editorBox.widthAnchor.constraint(equalTo: editorStack.widthAnchor),

            optionsCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            optionsStack.leadingAnchor.constraint(equalTo: optionsCard.leadingAnchor, constant: 14),
            optionsStack.trailingAnchor.constraint(equalTo: optionsCard.trailingAnchor, constant: -14),
            optionsStack.topAnchor.constraint(equalTo: optionsCard.topAnchor, constant: 12),
            optionsStack.bottomAnchor.constraint(equalTo: optionsCard.bottomAnchor, constant: -12),
            optionsDivider.widthAnchor.constraint(equalTo: optionsStack.widthAnchor),
            files.widthAnchor.constraint(equalTo: optionsStack.widthAnchor),
            instructionsLabel.widthAnchor.constraint(equalTo: optionsStack.widthAnchor),

            banner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            failureDisclosureLabel.widthAnchor.constraint(equalTo: failureControlsStack.widthAnchor),
            recoveryBanner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            spillRecoveryDisclosureLabel.widthAnchor.constraint(equalTo: spillRecoveryControlsStack.widthAnchor),

            footerSeparator.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            footerSeparator.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            footerSeparator.bottomAnchor.constraint(equalTo: footerSurface.topAnchor),

            footerSurface.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            footerSurface.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            footerSurface.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            footerActions.leadingAnchor.constraint(equalTo: footerSurface.leadingAnchor, constant: pad),
            footerActions.trailingAnchor.constraint(equalTo: footerSurface.trailingAnchor, constant: -pad),
            footerActions.topAnchor.constraint(equalTo: footerSurface.topAnchor, constant: 12),
            footerActions.bottomAnchor.constraint(equalTo: footerSurface.bottomAnchor, constant: -14),
        ])
        applyLocalization()
        languageCancellable = AppearancePreference.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyLocalization()
            }
        updateActionAvailability(); updateFiles(); window.center()
        // Inspect BOTH primary and secondary spill files asynchronously on `spillIOQueue` so
        // opening never blocks the main event loop and always reconciles RAM-restored fallbacks
        // against protected/conflicting disk spills (H15-04, H15-05, H15-16).
        startAsyncSpillProbe(initialHadMemoryState: restoredFromMemory != nil)
    }
    required init?(coder: NSCoder) { nil }

    private func syncSpillRecoveryVisibility() {
        switchAlternateSnapshotButton.isHidden = (alternateSnapshot == nil)
        let visible = hasProtectedUnreadableSpill || hasSpillConflict
        spillRecoveryBanner?.isHidden = !visible
        retrySpillRestoreButton.isHidden = !visible
        retrySpillRestoreButton.title = ErrorFeedback.text(hasSpillConflict && !hasProtectedUnreadableSpill ? "Resolve Drafts…" : "Try Again")
        let hasIncident = (spillRecoveryIncident != nil)
        spillRecoveryDisclosureLabel.isHidden = !hasIncident
        includeSpillFailureDiagnosticsCheckbox.isHidden = !hasIncident
        reportSpillFailureButton.isHidden = !hasIncident
        reviewSpillFailureButton.isHidden = !hasIncident
        if visible {
            spillRecoveryBanner?.applyTone(hasProtectedUnreadableSpill ? .error : .warning)
        }
    }

    private func presentUnreadableSpillRecovery(error: Error?) {
        let incident = ErrorFeedback.capture(.fileRead, error: error, stage: "material-spill-restore")
        spillRecoveryIncident = incident
        let d = IncidentDraft(incident)
        d.includeDocument = false
        d.materialContext = nil
        d.includeDiagnostics = (includeSpillFailureDiagnosticsCheckbox.state == .on)
        spillRecoveryDraft = d
        spillRecoveryLabel.stringValue = ErrorFeedback.text("Could not restore previously saved oversized edits. Retry restoring them or discard them to start fresh.")
        syncSpillRecoveryVisibility()
    }

    private func presentConflictSpillRecovery() {
        spillRecoveryLabel.stringValue = ErrorFeedback.text("Two saved draft versions exist on disk. Choose Resolve Drafts… to keep both or select a version.")
        syncSpillRecoveryVisibility()
    }

    private func adoptLoadedSpillState(_ preserved: PreservedMaterialState) {
        sampleSlot = preserved.sampleSlot
        documentSlot = preserved.documentSlot
        previousDocumentSlot = preserved.previousDocumentSlot
        alternateSnapshot = preserved.alternateSnapshot
        activeModeIndex = preserved.activeModeIndex
        if preserved.diagnosticsEditRevision > draft.diagnosticsEditRevision {
            draft.includeDiagnostics = preserved.includeDiagnostics
            draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
            draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
        }
        if preserved.diagnosticsContentRevision > draft.diagnosticsContentRevision {
            draft.customDiagnostics = preserved.customDiagnostics
            draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
        }
        if preserved.textEditRevision > draft.textEditRevision {
            draft.notes = preserved.notes
            draft.textEditRevision = preserved.textEditRevision
        }
        mode.selectItem(at: activeModeIndex)
        include.state = draft.includeDiagnostics ? .on : .off
        source.string = activeSlot?.text ?? ""
        updateFiles()
        updateActionAvailability()
    }

    private func startAsyncSpillProbe(initialHadMemoryState: Bool) {
        let id = draft.incident.id
        let dir = Self.spillDirectory
        let primaryURL = dir.appendingPathComponent(Self.spillFilename(for: id, slot: .primary))
        let secondaryURL = dir.appendingPathComponent(Self.spillFilename(for: id, slot: .secondary))
        let maxTotal = Self.maxSpillTotalBytes
        let reader = Self.spillFileReaderForTesting
        let remover = Self.spillFileRemoverForTesting
        spillRestoreToken &+= 1
        let capturedToken = spillRestoreToken
        let revisionAtProbeStart = resourceSelectionRevision
        isSpillRestoreInFlight = true
        Self.spillIOQueue.async { [weak self] in
            let primaryOutcome = Self.loadSpillStateOnWorker(at: primaryURL, maxTotalBytes: maxTotal, reader: reader)
            let secondaryOutcome = Self.loadSpillStateOnWorker(at: secondaryURL, maxTotalBytes: maxTotal, reader: reader)
            DispatchQueue.main.async {
                guard let self, !self.isClosed, self.spillRestoreToken == capturedToken else { return }
                self.isSpillRestoreInFlight = false
                let userEditedDuringProbe = self.resourceSelectionRevision > revisionAtProbeStart
                let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }

                func protect(slots: Set<SpillSlotKind>, error: Error?) {
                    var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                    rec.protectedSlots.formUnion(slots)
                    if let error { rec.lastError = error }
                    Self.spillProtectionByIncident[id] = rec
                }

                switch (primaryOutcome, secondaryOutcome) {
                case (.absent, .absent):
                    self.hasProtectedUnreadableSpill = false
                    self.hasSpillConflict = false
                    self.pendingPrimarySpillConflictState = nil
                    self.pendingSecondarySpillConflictState = nil
                    self.spillRecoveryIncident = nil
                    self.spillRecoveryDraft = nil
                    Self.spillProtectionByIncident.removeValue(forKey: id)
                    self.syncSpillRecoveryVisibility()

                case (.restored(let primaryState, _), .restored(let secondaryState, _)):
                    // H15-05: Both primary AND secondary spill files are readable — retain BOTH
                    // files untouched and surface explicit conflict resolution!
                    protect(slots: [.primary, .secondary], error: nil)
                    self.hasProtectedUnreadableSpill = false
                    self.hasSpillConflict = true
                    self.pendingPrimarySpillConflictState = primaryState
                    self.pendingSecondarySpillConflictState = secondaryState
                    if !initialHadMemoryState && !userEditedDuringProbe {
                        // Display the newer secondary draft while keeping BOTH files protected on disk!
                        self.adoptLoadedSpillState(secondaryState)
                    }
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    self.resourceSelectionRevision &+= 1
                    self.presentConflictSpillRecovery()

                case (.restored(let primaryState, let pURL), .absent):
                    if initialHadMemoryState || userEditedDuringProbe {
                        // Existing RAM fallback (H15-04) or edits made while async load ran (H15-16):
                        // keep disk spill protected and surface conflict instead of discarding either copy!
                        protect(slots: [.primary], error: nil)
                        self.hasProtectedUnreadableSpill = false
                        self.hasSpillConflict = true
                        self.pendingPrimarySpillConflictState = primaryState
                        self.pendingSecondarySpillConflictState = nil
                        self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                        self.resourceSelectionRevision &+= 1
                        self.presentConflictSpillRecovery()
                    } else {
                        self.adoptLoadedSpillState(primaryState)
                        if let v = primaryState.stateVersion {
                            Self.activeEditorAdoptedSlotVersions[id, default: [:]][.primary] = v
                        }
                        self.hasProtectedUnreadableSpill = false
                        self.hasSpillConflict = false
                        Self.spillProtectionByIncident.removeValue(forKey: id)
                        self.syncSpillRecoveryVisibility()
                        Self.spillIOQueue.async { try? effectiveRemover(pURL) }
                    }

                case (.absent, .restored(let secondaryState, let sURL)):
                    if initialHadMemoryState || userEditedDuringProbe {
                        protect(slots: [.secondary], error: nil)
                        self.hasProtectedUnreadableSpill = false
                        self.hasSpillConflict = true
                        self.pendingPrimarySpillConflictState = secondaryState
                        self.pendingSecondarySpillConflictState = nil
                        self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                        self.resourceSelectionRevision &+= 1
                        self.presentConflictSpillRecovery()
                    } else {
                        self.adoptLoadedSpillState(secondaryState)
                        if let v = secondaryState.stateVersion {
                            Self.activeEditorAdoptedSlotVersions[id, default: [:]][.secondary] = v
                        }
                        self.hasProtectedUnreadableSpill = false
                        self.hasSpillConflict = false
                        Self.spillProtectionByIncident.removeValue(forKey: id)
                        self.syncSpillRecoveryVisibility()
                        Self.spillIOQueue.async { try? effectiveRemover(sURL) }
                    }

                case (.unreadable(let err, _), .restored(let secondaryState, let sURL)):
                    protect(slots: [.primary], error: err)
                    self.hasProtectedUnreadableSpill = true
                    self.hasSpillConflict = false
                    if !initialHadMemoryState && !userEditedDuringProbe {
                        self.adoptLoadedSpillState(secondaryState)
                        if let v = secondaryState.stateVersion {
                            Self.activeEditorAdoptedSlotVersions[id, default: [:]][.secondary] = v
                        }
                        Self.spillIOQueue.async { try? effectiveRemover(sURL) }
                    } else {
                        protect(slots: [.secondary], error: nil)
                        self.hasSpillConflict = true
                        self.pendingSecondarySpillConflictState = secondaryState
                    }
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    self.resourceSelectionRevision &+= 1
                    self.presentUnreadableSpillRecovery(error: err)

                case (.restored(let primaryState, let pURL), .unreadable(let err, _)):
                    protect(slots: [.secondary], error: err)
                    self.hasProtectedUnreadableSpill = true
                    if !initialHadMemoryState && !userEditedDuringProbe {
                        self.adoptLoadedSpillState(primaryState)
                        if let v = primaryState.stateVersion {
                            Self.activeEditorAdoptedSlotVersions[id, default: [:]][.primary] = v
                        }
                        Self.spillIOQueue.async { try? effectiveRemover(pURL) }
                    } else {
                        protect(slots: [.primary], error: nil)
                        self.hasSpillConflict = true
                        self.pendingPrimarySpillConflictState = primaryState
                    }
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    self.resourceSelectionRevision &+= 1
                    self.presentUnreadableSpillRecovery(error: err)

                case (.unreadable(let err, _), .absent),
                     (.absent, .unreadable(let err, _)),
                     (.unreadable(let err, _), .unreadable):
                    var slots: Set<SpillSlotKind> = []
                    if case .unreadable = primaryOutcome { slots.insert(.primary) }
                    if case .unreadable = secondaryOutcome { slots.insert(.secondary) }
                    protect(slots: slots, error: err)
                    self.hasProtectedUnreadableSpill = true
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    if initialHadMemoryState || userEditedDuringProbe {
                        self.resourceSelectionRevision &+= 1
                    }
                    self.presentUnreadableSpillRecovery(error: err)
                }
            }
        }
    }

    @objc private func switchAlternateSnapshot() {
        guard let alt = alternateSnapshot else { return }
        commitCurrentEditorText()
        let current = RetainedConflictSnapshot(
            sampleSlot: sampleSlot,
            documentSlot: documentSlot,
            previousDocumentSlot: previousDocumentSlot,
            activeModeIndex: activeModeIndex,
            includeDiagnostics: draft.includeDiagnostics,
            diagnosticsEditRevision: draft.diagnosticsEditRevision,
            diagnosticsContentRevision: draft.diagnosticsContentRevision,
            explicitDiagnosticsChoice: draft.explicitDiagnosticsChoice,
            customDiagnostics: draft.customDiagnostics,
            notes: draft.notes,
            textEditRevision: draft.textEditRevision
        )
        sampleSlot = alt.sampleSlot
        documentSlot = alt.documentSlot
        previousDocumentSlot = alt.previousDocumentSlot
        activeModeIndex = alt.activeModeIndex
        draft.includeDiagnostics = alt.includeDiagnostics
        draft.customDiagnostics = alt.customDiagnostics
        draft.notes = alt.notes
        alternateSnapshot = current
        mode.selectItem(at: activeModeIndex)
        include.state = draft.includeDiagnostics ? .on : .off
        source.string = activeSlot?.text ?? ""
        resourceSelectionRevision &+= 1
        invalidatePendingZIP(clearStatusMessage: false)
        updateFiles()
        updateActionAvailability()
        syncSpillRecoveryVisibility()
    }

    @objc private func retrySpillRestore() {
        guard !isSpillRestoreInFlight else { return }
        commitCurrentEditorText()
        let id = draft.incident.id
        let dir = Self.spillDirectory
        let primaryURL = dir.appendingPathComponent(Self.spillFilename(for: id, slot: .primary))
        let secondaryURL = dir.appendingPathComponent(Self.spillFilename(for: id, slot: .secondary))
        let maxTotal = Self.maxSpillTotalBytes
        let reader = Self.spillFileReaderForTesting
        let remover = Self.spillFileRemoverForTesting
        let writer = Self.spillFileWriterForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        let maxEntry = Self.maxSpillEntryBytes
        let capturedRevision = resourceSelectionRevision
        isSpillRestoreInFlight = true

        Self.spillIOQueue.async { [weak self] in
            let primaryOutcome = Self.loadSpillStateOnWorker(at: primaryURL, maxTotalBytes: maxTotal, reader: reader)
            let secondaryOutcome = Self.loadSpillStateOnWorker(at: secondaryURL, maxTotalBytes: maxTotal, reader: reader)
            DispatchQueue.main.async {
                guard let self, !self.isClosed else { return }
                self.isSpillRestoreInFlight = false
                let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }

                let recoveredState: PreservedMaterialState?
                let stillUnreadableError: Error?
                let hasBothReadable: Bool
                switch (primaryOutcome, secondaryOutcome) {
                case (.absent, .absent):
                    self.hasProtectedUnreadableSpill = false
                    self.hasSpillConflict = false
                    self.pendingPrimarySpillConflictState = nil
                    self.pendingSecondarySpillConflictState = nil
                    self.spillRecoveryIncident = nil
                    self.spillRecoveryDraft = nil
                    Self.spillProtectionByIncident.removeValue(forKey: id)
                    self.syncSpillRecoveryVisibility()
                    return
                case (.restored(let p, _), .restored(_, _)):
                    recoveredState = p
                    stillUnreadableError = nil
                    hasBothReadable = true
                case (.restored(let p, _), .absent):
                    recoveredState = p
                    stillUnreadableError = nil
                    hasBothReadable = false
                case (.absent, .restored(let s, _)):
                    recoveredState = s
                    stillUnreadableError = nil
                    hasBothReadable = false
                case (.unreadable(let err, _), _), (_, .unreadable(let err, _)):
                    recoveredState = nil
                    stillUnreadableError = err
                    hasBothReadable = false
                }

                guard let preserved = recoveredState else {
                    self.hasProtectedUnreadableSpill = true
                    self.presentUnreadableSpillRecovery(error: stillUnreadableError)
                    return
                }

                let currentHasNewEdits = hasBothReadable
                    || self.hasSpillConflict
                    || (self.resourceSelectionRevision > self.materialEditRevisionAtUnreadableLoad)
                    || (capturedRevision > self.materialEditRevisionAtUnreadableLoad)
                var choice: SpillRestoreConflictChoice = .useRestored
                if currentHasNewEdits {
                    if let hook = Self.confirmSpillRestoreConflictForTesting {
                        choice = hook(self)
                    } else if FeedbackPanelStyle.isRunningUnderXCTest {
                        choice = .keepBoth
                    } else {
                        let alert = NSAlert()
                        alert.alertStyle = .informational
                        alert.messageText = ErrorFeedback.text("Restore previously saved edits?")
                        alert.informativeText = ErrorFeedback.text("You edited the current draft while the earlier oversized copy was unreadable. Keep both versions, replace with the restored copy, or keep your current edits.")
                        alert.addButton(withTitle: ErrorFeedback.text("Keep Both"))
                        alert.addButton(withTitle: ErrorFeedback.text("Use Restored Copy"))
                        alert.addButton(withTitle: ErrorFeedback.text("Keep Current Edits"))
                        switch alert.runModal() {
                        case .alertSecondButtonReturn: choice = .useRestored
                        case .alertThirdButtonReturn: choice = .keepCurrent
                        default: choice = .keepBoth
                        }
                    }
                }

                if choice == .keepCurrent {
                    self.setStatus(.key("Kept your current edits. Previously saved copy remains on disk until discarded."))
                    return
                }

                if choice == .keepBoth {
                    // H15-07: Preserve the COMPLETE conflicting snapshot (sample, document, previous
                    // document, resources, and mode) in `alternateSnapshot` without dropping inactive
                    // slots or clobbering `previousDocumentSlot`. Consume spill files ONLY AFTER the
                    // combined snapshot has a verified destination (RAM or verified atomic spill)!
                    self.commitCurrentEditorText()
                    let conflictingFullSnapshot = preserved.asConflictSnapshot()
                    let proposedCombined = PreservedMaterialState(
                        stateVersion: UUID(),
                        sampleSlot: self.sampleSlot,
                        documentSlot: self.documentSlot,
                        previousDocumentSlot: self.previousDocumentSlot,
                        activeModeIndex: self.activeModeIndex,
                        includeDiagnostics: self.draft.includeDiagnostics,
                        diagnosticsEditRevision: self.draft.diagnosticsEditRevision,
                        diagnosticsContentRevision: self.draft.diagnosticsContentRevision,
                        explicitDiagnosticsChoice: self.draft.explicitDiagnosticsChoice,
                        customDiagnostics: self.draft.customDiagnostics,
                        notes: self.draft.notes,
                        textEditRevision: self.draft.textEditRevision,
                        alternateSnapshot: conflictingFullSnapshot
                    )

                    let finishKeepBothAdopted: (Bool) -> Void = { [weak self] consumedDiskFiles in
                        guard let self, !self.isClosed else { return }
                        self.alternateSnapshot = conflictingFullSnapshot
                        if preserved.diagnosticsEditRevision > self.draft.diagnosticsEditRevision {
                            self.draft.includeDiagnostics = preserved.includeDiagnostics
                            self.draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
                            self.draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
                        }
                        if preserved.diagnosticsContentRevision > self.draft.diagnosticsContentRevision {
                            self.draft.customDiagnostics = preserved.customDiagnostics
                            self.draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
                        }
                        if preserved.textEditRevision > self.draft.textEditRevision {
                            self.draft.notes = preserved.notes
                            self.draft.textEditRevision = preserved.textEditRevision
                        }
                        if consumedDiskFiles {
                            self.hasProtectedUnreadableSpill = false
                            self.hasSpillConflict = false
                            self.pendingPrimarySpillConflictState = nil
                            self.pendingSecondarySpillConflictState = nil
                            self.spillRecoveryIncident = nil
                            self.spillRecoveryDraft = nil
                            Self.spillProtectionByIncident.removeValue(forKey: id)
                        }
                        self.resourceSelectionRevision &+= 1
                        self.invalidatePendingZIP(clearStatusMessage: false)
                        self.updateFiles()
                        self.updateActionAvailability()
                        self.syncSpillRecoveryVisibility()
                        self.setStatus(.key("Kept both versions. Switch material mode or use Restore Previous Document to access both drafts.", tone: .success))
                    }

                    if proposedCombined.approximateByteSize <= Self.maxPreservedByteBudget {
                        Self.storePreservedStateInMemory(proposedCombined, for: id)
                        Self.spillIOQueue.async {
                            try? effectiveRemover(primaryURL)
                            try? effectiveRemover(secondaryURL)
                            DispatchQueue.main.async { finishKeepBothAdopted(true) }
                        }
                    } else {
                        // Combined exceeds RAM budget: write combined snapshot atomically FIRST before
                        // retiring secondary; if combined write cannot fit, retain BOTH disk files untouched!
                        let redundancy = Self.captureQuotaRedundancySnapshot(writingIncidentID: id, preserveProtectedPrimary: false)
                        Self.spillIOQueue.async {
                            let persisted = Self.writeSpillStateOnWorker(
                                proposedCombined,
                                for: id,
                                preserveProtectedPrimary: false,
                                dir: dir,
                                maxEntryBytes: maxEntry,
                                maxTotalBytes: maxTotal,
                                redundancy: redundancy,
                                reader: reader,
                                writer: writer,
                                remover: remover,
                                enumerator: enumerator
                            )
                            if persisted {
                                try? effectiveRemover(secondaryURL)
                            }
                            DispatchQueue.main.async {
                                if persisted {
                                    if let ver = proposedCombined.stateVersion {
                                        Self.activeEditorAdoptedSlotVersions[id, default: [:]][.primary] = ver
                                    }
                                    finishKeepBothAdopted(true)
                                } else {
                                    // Could not persist combined state: keep in-memory alternateSnapshot
                                    // AND retain both spill files untouched on disk!
                                    finishKeepBothAdopted(false)
                                }
                            }
                        }
                    }
                    return
                }

                // `.useRestored`: adopt the restored draft completely and remove consumed spill files off-main.
                self.adoptLoadedSpillState(preserved)
                if let ver = preserved.stateVersion {
                    Self.activeEditorAdoptedSlotVersions[id, default: [:]][.primary] = ver
                }
                self.hasProtectedUnreadableSpill = false
                self.hasSpillConflict = false
                self.pendingPrimarySpillConflictState = nil
                self.pendingSecondarySpillConflictState = nil
                self.spillRecoveryIncident = nil
                self.spillRecoveryDraft = nil
                Self.spillProtectionByIncident.removeValue(forKey: id)
                self.resourceSelectionRevision &+= 1
                self.invalidatePendingZIP(clearStatusMessage: false)
                self.syncSpillRecoveryVisibility()
                self.setStatus(.key("Restored previous draft notes.", tone: .success))
                Self.spillIOQueue.async {
                    try? effectiveRemover(primaryURL)
                    try? effectiveRemover(secondaryURL)
                }
            }
        }
    }

    @objc private func toggleSpillFailureDiagnostics() {
        spillRecoveryDraft?.includeDiagnostics = (includeSpillFailureDiagnosticsCheckbox.state == .on)
    }

    @objc private func reportSpillFailure() {
        guard let spillDraft = spillRecoveryDraft else { return }
        spillDraft.includeDiagnostics = (includeSpillFailureDiagnosticsCheckbox.state == .on)
        if let handler = failureReportHandler {
            handler(spillDraft, false)
            return
        }
        ErrorFeedback.report(spillDraft, review: false, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    @objc private func reviewSpillFailure() {
        guard let spillDraft = spillRecoveryDraft else { return }
        spillDraft.includeDiagnostics = (includeSpillFailureDiagnosticsCheckbox.state == .on)
        if let handler = failureReportHandler {
            handler(spillDraft, true)
            return
        }
        ErrorFeedback.report(spillDraft, review: true, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    private func recordOperationFailure(_ incident: ErrorIncident) {
        operationFailureRevision &+= 1
        lastFailureIncident = incident
        let failureDraft = IncidentDraft(incident)
        // Never include the selected material automatically when reporting a material-handling error (H10-49).
        failureDraft.includeDocument = false
        failureDraft.materialContext = nil
        failureDraft.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
        lastFailureDraft = failureDraft
        failureControlsStack.isHidden = false
        statusBanner?.isHidden = false
        statusBanner?.applyTone(.error)
    }

    private func clearOperationFailure() {
        lastFailureIncident = nil
        lastFailureDraft = nil
        failureControlsStack.isHidden = true
        // Never hide the independent `spillRecoveryBanner` when clearing transient failures (H15-15).
        syncStatusBannerTone()
        syncSpillRecoveryVisibility()
    }

    @objc private func toggleFailureDiagnostics() {
        lastFailureDraft?.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
    }

    @objc private func reportLastFailure() {
        guard let failureDraft = lastFailureDraft else { return }
        failureDraft.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
        if let handler = failureReportHandler {
            handler(failureDraft, false)
            return
        }
        // One-action contextual route without compulsory local editor, falling back on browser launch failure (H11-19).
        ErrorFeedback.report(failureDraft, review: false, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    @objc private func reviewLastFailure() {
        guard let failureDraft = lastFailureDraft else { return }
        failureDraft.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
        if let handler = failureReportHandler {
            handler(failureDraft, true)
            return
        }
        ErrorFeedback.report(failureDraft, review: true, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    private func invalidatePendingZIP(clearStatusMessage: Bool = true, cancelConfirmedWrite: Bool = true) {
        let hadActiveOrPreparedZIP = (prepareZIPArbiter != nil) || (zipCommitArbiter != nil) || (packageURL != nil)
        zipOperationRevision &+= 1
        if let prep = prepareZIPArbiter {
            prep.tryCancelBeforeCommit()
            prepareZIPArbiter = nil
        }
        if cancelConfirmedWrite, let arbiter = zipCommitArbiter {
            if arbiter.tryCancelBeforeCommit() {
                zipCommitArbiter = nil
            }
            // If `arbiter` is already `.committing`, keep it owned until its rename finishes (H11-02);
            // DestinationPublicationQueue orders any subsequent Save right behind it cleanly.
        }
        packageURL = nil
        packageDigestSHA256 = nil
        packageSelectionRevision = 0
        updateActionAvailability()
        if clearStatusMessage && hadActiveOrPreparedZIP {
            setStatus(.key("Selection changed. Save a new ZIP before attaching it on GitHub."))
        }
    }

    private func updateActionAvailability() {
        let busy = isChoosingDocument || isValidatingResources
        let hasSelection = activeSlot != nil && !busy
        saveButton.isEnabled = hasSelection && prepareZIPArbiter == nil && zipCommitArbiter == nil
        openPageButton.isEnabled = hasSelection
        showZIPButton.isEnabled = !busy && packageURL != nil && packageDigestSHA256 != nil && packageSelectionRevision == resourceSelectionRevision
        // Keep Restore Previous Document available whenever a prior edited document is saved,
        // including across mode switches and cancelled pickers (H09).
        restoreDocumentButton.isHidden = (previousDocumentSlot == nil) || isChoosingDocument
    }

    private func clearBusyDocumentStatus(forToken token: UInt64? = nil) {
        guard let activeToken = busyDocumentStatusToken else { return }
        if let token, activeToken != token { return }
        busyDocumentStatusToken = nil
        if currentStatusKind == .preparingDocument {
            setStatus(.none)
        }
    }

    func textDidChange(_ notification: Notification) {
        resourceSelectionRevision &+= 1
        // Detach any obsolete slow-volume resource validation immediately on selection edit (H10-47).
        validatingResourceSelectionRevision = nil
        // Abandoning an in-flight document load via text edit clears its busy status and re-enables actions (H8-27).
        if isChoosingDocument {
            isChoosingDocument = false
            clearBusyDocumentStatus()
        }
        // After a failed document replacement (documentSlot == nil), pasting or typing into the
        // editor must NEVER silently overwrite a non-empty existing sample (H9-37):
        // - If `sampleSlot.text` is empty, route into sample mode so Save/Open immediately work.
        // - If `sampleSlot.text` already has user content, create a separate fallback draft in
        //   `documentSlot` so BOTH `sampleSlot` AND `previousDocumentSlot` stay recoverable!
        if activeModeIndex == 1 && documentSlot == nil && !source.string.isEmpty {
            if sampleSlot.text.isEmpty {
                sampleSlot.text = source.string
                activeModeIndex = 0
                mode.selectItem(at: 0)
                setStatus(.none)
            } else {
                documentSlot = MaterialSlot(
                    text: source.string,
                    originalURL: nil,
                    provenance: "user-edited-fallback-sample",
                    displayName: "sample.md",
                    resources: []
                )
                setStatus(.key("Kept your existing fragment separately. Switch to Failed fragment to view it, or Restore Previous Document."))
            }
            updateActionAvailability()
            updateFiles()
        } else {
            commitCurrentEditorText()
        }
        invalidatePendingZIP()
    }

    @objc private func toggleIncludeDiagnostics() {
        draft.includeDiagnostics = include.state == .on
        draft.diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: draft.incident.id)
        draft.explicitDiagnosticsChoice = true
        invalidatePendingZIP()
    }

    /// Exposed internally for testing explicit diagnostics opt-out/opt-in in the materials window (H02).
    func setIncludeDiagnosticsForTesting(_ enabled: Bool) {
        include.state = enabled ? .on : .off
        toggleIncludeDiagnostics()
    }

    /// Pulls latest edits from the live parent general report (if open) before packaging or handoff (H10-02).
    @discardableResult
    func syncFromLiveParent() -> Bool {
        let provider = liveParentDraftProvider ?? ErrorFeedback.liveGeneralDraftSnapshotProvider
        guard let latest = provider?(draft.incident.id) else { return false }
        return syncWithOutcome(from: latest)
    }

    /// Synchronizes edits and diagnostic privacy selection when re-opening a retained material window
    /// without rewinding newer explicit choices or losing newer general-form notes (H9-35, H9-36, H10-02).
    func sync(from incoming: IncidentDraft) {
        _ = syncWithOutcome(from: incoming)
    }

    @discardableResult
    private func syncWithOutcome(from incoming: IncidentDraft) -> Bool {
        var changed = false
        if incoming.textEditRevision > draft.textEditRevision ||
            (draft.textEditRevision == 0 && incoming.textEditRevision == 0 && incoming.notes != draft.notes && !incoming.notes.isEmpty) {
            if draft.notes != incoming.notes || draft.textEditRevision != incoming.textEditRevision {
                draft.notes = incoming.notes
                draft.textEditRevision = max(draft.textEditRevision, incoming.textEditRevision)
                changed = true
            }
        }
        let shouldAdoptDiagnosticsChoice: Bool
        if incoming.diagnosticsEditRevision > draft.diagnosticsEditRevision {
            shouldAdoptDiagnosticsChoice = true
        } else if incoming.diagnosticsEditRevision < draft.diagnosticsEditRevision {
            shouldAdoptDiagnosticsChoice = false
        } else if draft.explicitDiagnosticsChoice {
            // Preserve the materials window's own explicit inclusion choice when parent snapshot is no newer (H9-35).
            shouldAdoptDiagnosticsChoice = false
        } else {
            shouldAdoptDiagnosticsChoice = incoming.explicitDiagnosticsChoice
                || (incoming.includeDiagnostics != draft.includeDiagnostics)
        }
        if shouldAdoptDiagnosticsChoice {
            if draft.includeDiagnostics != incoming.includeDiagnostics ||
                draft.diagnosticsEditRevision != incoming.diagnosticsEditRevision {
                draft.includeDiagnostics = incoming.includeDiagnostics
                draft.diagnosticsEditRevision = max(draft.diagnosticsEditRevision, incoming.diagnosticsEditRevision)
                draft.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice || incoming.explicitDiagnosticsChoice
                changed = true
            }
        }
        // Synchronize diagnostic *content* independently from inclusion choice so Reset Diagnostics
        // and Clear Settings History always propagate to open children even when explicit inclusion is set (H11-01).
        let shouldAdoptDiagnosticsContent: Bool
        if incoming.diagnosticsContentRevision > draft.diagnosticsContentRevision {
            shouldAdoptDiagnosticsContent = true
        } else if incoming.diagnosticsContentRevision < draft.diagnosticsContentRevision {
            shouldAdoptDiagnosticsContent = false
        } else if shouldAdoptDiagnosticsChoice || !draft.explicitDiagnosticsChoice {
            shouldAdoptDiagnosticsContent = (incoming.customDiagnostics != draft.customDiagnostics)
        } else {
            shouldAdoptDiagnosticsContent = false
        }
        if shouldAdoptDiagnosticsContent {
            if draft.customDiagnostics != incoming.customDiagnostics ||
                draft.diagnosticsContentRevision != incoming.diagnosticsContentRevision {
                draft.customDiagnostics = incoming.customDiagnostics
                draft.diagnosticsContentRevision = max(draft.diagnosticsContentRevision, incoming.diagnosticsContentRevision)
                changed = true
            }
        }
        include.state = draft.includeDiagnostics ? .on : .off
        if changed {
            invalidatePendingZIP()
        }
        return changed
    }

    private func commitCurrentEditorText() {
        if activeModeIndex == 1 {
            if var doc = documentSlot {
                doc.text = source.string
                documentSlot = doc
            }
        } else {
            sampleSlot.text = source.string
        }
    }

    /// Exposed internally for deterministic testing of sample edits before choosing a document.
    func setEditorTextForTesting(_ text: String) {
        source.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: source))
    }

    @objc private func changeMaterialMode() {
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        // Switching active mode detaches any obsolete slow-volume resource validation (H10-47).
        validatingResourceSelectionRevision = nil
        if isChoosingDocument {
            isChoosingDocument = false
            clearBusyDocumentStatus()
        }
        invalidatePendingZIP()
        if mode.indexOfSelectedItem == 1 {
            if let doc = documentSlot {
                activeModeIndex = 1
                source.string = doc.text
            } else {
                // Keep sample mode active with preserved sample text if user cancels the picker,
                // and keep previousDocumentSlot available for Restore Previous Document (H09).
                mode.selectItem(at: 0)
                activeModeIndex = 0
                source.string = sampleSlot.text
                chooseDocument()
            }
        } else {
            activeModeIndex = 0
            source.string = sampleSlot.text
        }
        updateActionAvailability()
        updateFiles()
    }

    /// Exposed internally for unit testing document replacement and mode switching without modal dialogs.
    func selectMode(_ index: Int) {
        mode.selectItem(at: index)
        changeMaterialMode()
    }

    @objc func restorePreviousDocument() {
        guard let previous = previousDocumentSlot else { return }
        // Commit any unsaved edits in the currently active sample/editor before restoring the prior document (H5-07).
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        validatingResourceSelectionRevision = nil
        isChoosingDocument = false
        clearBusyDocumentStatus()
        // Swap instead of discarding `documentSlot` so a newly pasted fallback draft stays recoverable (H10-46).
        let displacedDocument = documentSlot
        documentSlot = previous
        previousDocumentSlot = displacedDocument
        activeModeIndex = 1
        mode.selectItem(at: 1)
        source.string = previous.text
        clearOperationFailure()
        invalidatePendingZIP(clearStatusMessage: false)
        setStatus(.none)
        updateActionAvailability()
        updateFiles()
    }

    private func commitChosenDocumentResult(_ result: Result<FeedbackReproduction.Snapshot, Error>, url: URL) {
        switch result {
        case .success(let snapshot):
            previousDocumentSlot = nil
            documentSlot = MaterialSlot(
                text: snapshot.source,
                originalURL: url,
                provenance: "selected-at-report-time",
                displayName: url.lastPathComponent,
                resources: []
            )
            activeModeIndex = 1
            mode.selectItem(at: 1)
            source.string = snapshot.source
            clearOperationFailure()
            setStatus(.key("This is the file selected now, not a verified snapshot from the failure."))
            updateActionAvailability()
            updateFiles()
        case .failure(let error):
            // Preserve the previous edited document for explicit restore, clear active selection
            // so Save ZIP and Open Feedback Page cannot act on stale material after a failed replacement.
            if let existing = documentSlot {
                previousDocumentSlot = existing
            }
            documentSlot = nil
            activeModeIndex = 1
            mode.selectItem(at: 1)
            source.string = ""
            setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
            // Capture safe material-read incident without attaching the failed document (H10-49).
            let incident = ErrorFeedback.capture(
                DocumentOpenSupport.failureKind(for: error),
                error: error,
                reason: DocumentOpenSupport.failureReason(for: error, url: url),
                stage: "material-read"
            )
            recordOperationFailure(incident)
            updateActionAvailability()
            updateFiles()
        }
    }

    /// Exposed internally for unit testing complete replacement of document slot without NSOpenPanel.
    func applyChosenDocument(_ url: URL) {
        // Preserve any unsaved edits made in the currently visible sample/document slot BEFORE replacing the editor!
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        validatingResourceSelectionRevision = nil
        invalidatePendingZIP(clearStatusMessage: false)
        commitChosenDocumentResult(Result { try FeedbackReproduction.document(url) }, url: url)
    }

    /// Exposed internally for deterministic testing of async document replacement races (H6-05).
    func beginChooseDocumentForTesting(_ url: URL) {
        beginChooseDocument(url)
    }

    private func beginChooseDocument(_ url: URL) {
        // Read user-chosen replacement document off the main thread so slow volumes cannot freeze
        // the window (H5-12), while disabling Save/Open/ShowZIP and binding every in-flight ZIP to
        // the exact selection revision so old content can never be handed off or kept as current ZIP (H6-05).
        commitCurrentEditorText()
        isChoosingDocument = true
        validatingResourceSelectionRevision = nil
        activeDocumentChooseToken &+= 1
        let chooseToken = activeDocumentChooseToken
        busyDocumentStatusToken = chooseToken
        resourceSelectionRevision &+= 1
        let capturedRev = resourceSelectionRevision
        invalidatePendingZIP(clearStatusMessage: false)
        updateActionAvailability()
        setStatus(.preparingDocument)
        let reader = documentReaderForTesting ?? { try FeedbackReproduction.document($0) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try reader(url) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeDocumentChooseToken == chooseToken else { return }
                self.isChoosingDocument = false
                self.clearBusyDocumentStatus(forToken: chooseToken)
                guard !self.isClosed, self.resourceSelectionRevision == capturedRev else {
                    self.updateActionAvailability()
                    return
                }
                self.invalidatePendingZIP(clearStatusMessage: false)
                self.commitChosenDocumentResult(result, url: url)
            }
        }
    }

    /// Shared allowed extensions for replacement document picking, including all supported Markdown/diagram formats (H10-51).
    static var allowedDocumentFileExtensions: [String] {
        Array(Set(DocumentContentTypes.supportedExtensions).union(["txt"])).sorted()
    }

    @objc private func chooseDocument() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedFileTypes = Self.allowedDocumentFileExtensions
        guard panel.runModal() == .OK, let url = panel.url else { return }
        beginChooseDocument(url)
    }

    /// Tracks the in-flight async resource validation revision so package/handoff actions wait
    /// until validation settles instead of handing off stale resources (H7-11).
    private var validatingResourceSelectionRevision: UInt64?
    var isValidatingResources: Bool { validatingResourceSelectionRevision != nil }

    /// Exposed internally for deterministic testing of overlapping resource validations and removals.
    func applyResourceSelectionAsync(
        _ selectedURLs: [URL],
        validator: ((String, URL, [URL], UUID) -> Bool)? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        commitCurrentEditorText()
        guard activeModeIndex == 1, let doc = documentSlot, let originalURL = doc.originalURL else {
            setStatus(.key("Choose a document first to resolve its referenced resources."))
            completion?(false)
            return
        }
        resourceSelectionRevision &+= 1
        let capturedSelectionRev = resourceSelectionRevision
        validatingResourceSelectionRevision = capturedSelectionRev
        invalidatePendingZIP(clearStatusMessage: false)
        updateActionAvailability()
        let text = doc.text
        let incidentID = draft.incident.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let valid: Bool
            if let validator {
                valid = validator(text, originalURL, selectedURLs, incidentID)
            } else {
                valid = (try? FeedbackReproduction.prepare(source: text, mode: "document", diagnostics: "", incident: incidentID, originalURL: originalURL, resources: selectedURLs)) != nil
            }
            DispatchQueue.main.async {
                guard let self else {
                    completion?(false)
                    return
                }
                if self.validatingResourceSelectionRevision == capturedSelectionRev {
                    self.validatingResourceSelectionRevision = nil
                }
                guard !self.isClosed,
                      self.resourceSelectionRevision == capturedSelectionRev,
                      self.activeModeIndex == 1,
                      var currentDoc = self.documentSlot,
                      currentDoc.originalURL == originalURL else {
                    self.updateActionAvailability()
                    completion?(false)
                    return
                }
                if valid {
                    let hadZIP = (self.zipCommitArbiter != nil) || (self.packageURL != nil)
                    currentDoc.resources = selectedURLs
                    self.documentSlot = currentDoc
                    self.clearOperationFailure()
                    self.invalidatePendingZIP()
                    if !hadZIP, case .key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", _) = self.currentStatusKind {
                        self.setStatus(.none)
                    }
                    self.updateFiles()
                    self.updateActionAvailability()
                    completion?(true)
                } else {
                    self.setStatus(.key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, reason: .invalidInput, stage: "material-validate"))
                    self.updateActionAvailability()
                    completion?(false)
                }
            }
        }
    }

    @objc private func chooseResources() {
        commitCurrentEditorText()
        guard activeModeIndex == 1, let doc = documentSlot, let originalURL = doc.originalURL else {
            setStatus(.key("Choose a document first to resolve its referenced resources."))
            return
        }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false; panel.directoryURL = originalURL.deletingLastPathComponent()
        guard panel.runModal() == .OK else { return }
        applyResourceSelectionAsync(panel.urls)
    }

    @objc func removeResources() {
        let hadZIP = (zipCommitArbiter != nil) || (packageURL != nil)
        resourceSelectionRevision &+= 1
        validatingResourceSelectionRevision = nil
        if isChoosingDocument {
            isChoosingDocument = false
            clearBusyDocumentStatus()
        }
        if activeModeIndex == 1, var doc = documentSlot {
            doc.resources = []
            documentSlot = doc
        } else {
            sampleSlot.resources = []
        }
        clearOperationFailure()
        invalidatePendingZIP()
        if !hadZIP {
            if case .key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", _) = currentStatusKind {
                setStatus(.none)
            } else if case .key("Choose a document first to resolve its referenced resources.", _) = currentStatusKind {
                setStatus(.none)
            }
        }
        updateFiles()
        updateActionAvailability()
    }

    private func updateFiles() {
        let currentResources = activeSlot?.resources ?? []
        files.stringValue = ErrorFeedback.text("Selected resources:") + " " + (currentResources.isEmpty ? "0" : currentResources.map(\.lastPathComponent).joined(separator: ", "))
    }

    /// Runs frozen package preparation and ZIP compression off the main thread, guarded by revision,
    /// selection revision, closure, destination-ordered publication, and atomic pre-commit arbitration
    /// so obsolete or cancelled writes can never replace a newer confirmed selection (H6-05, H10-48, H11-02).
    func writePackageAsync(
        to url: URL,
        package: FeedbackReproduction.Package,
        expectedSelectionRevision: UInt64? = nil,
        completion: ((Result<URL, Error>) -> Void)? = nil
    ) {
        let targetSelectionRev = expectedSelectionRevision ?? resourceSelectionRevision
        guard !isChoosingDocument, !isValidatingResources, resourceSelectionRevision == targetSelectionRev else {
            completion?(.failure(CancellationError()))
            return
        }
        zipOperationRevision &+= 1
        let capturedOpRev = zipOperationRevision
        zipCommitArbiter?.tryCancelBeforeCommit()
        let arbiter = ZIPCommitArbiter()
        zipCommitArbiter = arbiter
        let compressor = compressorURL
        let customWriterWithDigest = zipWriterWithDigestForTesting
        let customWriter = zipWriterForTesting
        let detachedPresenter = detachedZIPSaveFailurePresenterForTesting
        updateActionAvailability()
        setStatus(.key("Preparing ZIP…"))

        func presentDetachedZIPFailure(_ writeError: Error, destination: URL) {
            let failureIncident = ErrorFeedback.capture(.general, error: writeError, stage: "material-package")
            let retryZIPSave: () -> Void = {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "FluxMarkdown-reproduction.zip"
                panel.allowedFileTypes = ["zip"]
                guard panel.runModal() == .OK, let retryURL = panel.url else { return }
                DestinationPublicationQueue.shared.enqueueConfirmedWriteWithOutcome(to: retryURL) { isSuperseded, done in
                    guard !isSuperseded() else { done(.superseded); return }
                    let retryResult = Result {
                        _ = try package.writeZIP(to: retryURL, shouldCancel: isSuperseded, compressorURL: compressor)
                    }
                    switch retryResult {
                    case .success:
                        done(.succeeded)
                    case .failure(let retryErr):
                        done(.failed)
                        DispatchQueue.main.async {
                            presentDetachedZIPFailure(retryErr, destination: retryURL)
                        }
                    }
                }
            }
            if let detachedPresenter {
                detachedPresenter(failureIncident, destination, writeError, retryZIPSave)
            } else if !FeedbackPanelStyle.isRunningUnderXCTest {
                ErrorFeedback.present(
                    failureIncident,
                    guidance: "Could not save the reproduction ZIP. Choose another folder to retry saving this package.",
                    recoveryTitle: "Choose Another Folder",
                    recovery: retryZIPSave
                )
            }
        }

        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithOutcome(to: url) { [weak self] isSuperseded, releaseQueue in
            let result: Result<(url: URL, digest: String), Error> = Result {
                if arbiter.isCancelled {
                    throw CancellationError()
                }
                if isSuperseded() {
                    throw DestinationSupersededError()
                }
                let beforeCommit: () -> Bool = {
                    !isSuperseded() && arbiter.tryBeginCommit()
                }
                // Bind Show ZIP verification strictly to the exact staged archive digest returned by
                // `writeZIP` BEFORE/AT atomic publication — never trust a post-publish destination readback
                // that another process could have replaced in between (H12-14).
                let stagedDigest: String
                if let customWriterWithDigest {
                    stagedDigest = try customWriterWithDigest(package, url, { arbiter.isCancelled || isSuperseded() }, beforeCommit)
                } else if let customWriter {
                    try customWriter(package, url, { arbiter.isCancelled || isSuperseded() }, beforeCommit)
                    let writtenBytes = try BoundedFileReader.read(url, maxBytes: FeedbackAttachmentJob.maxArchiveBytes, rejectSymlink: true)
                    stagedDigest = FeedbackAttachmentClient.digest(writtenBytes)
                } else {
                    stagedDigest = try package.writeZIP(
                        to: url,
                        shouldCancel: { arbiter.isCancelled || isSuperseded() },
                        beforeCommit: beforeCommit,
                        compressorURL: compressor
                    )
                }
                arbiter.markCommitted()
                return (url, stagedDigest)
            }
            switch result {
            case .success:
                releaseQueue(.succeeded)
            case .failure(is DestinationSupersededError):
                releaseQueue(.superseded)
            case .failure(is CancellationError):
                releaseQueue(.cancelled)
            case .failure:
                releaseQueue(.failed)
            }
            DispatchQueue.main.async {
                guard let self else {
                    // Window closed after destination confirmation: keep confirmed write alive and
                    // surface any real I/O failure through a surviving recoverable owner (H14-13).
                    if case .failure(let writeError) = result,
                       !(writeError is CancellationError),
                       !(writeError is DestinationSupersededError) {
                        presentDetachedZIPFailure(writeError, destination: url)
                    }
                    completion?(result.map(\.url))
                    return
                }
                if self.zipCommitArbiter === arbiter { self.zipCommitArbiter = nil }
                let stillCurrent = !self.isClosed
                    && !self.isChoosingDocument
                    && self.zipOperationRevision == capturedOpRev
                    && self.resourceSelectionRevision == targetSelectionRev
                if !stillCurrent {
                    // If the confirmed write finished after close or selection edit, surface real
                    // failures through a surviving owner and report committed saves accurately (H10-48, H11-02, H14-13).
                    switch result {
                    case .success(let saved):
                        if !self.isClosed && self.packageURL == nil {
                            self.setStatus(.key("Previous ZIP write finished before cancellation. Save a new ZIP for your updated selection."))
                        }
                        self.updateActionAvailability()
                        completion?(.success(saved.url))
                    case .failure(let writeError) where !(writeError is CancellationError) && !(writeError is DestinationSupersededError):
                        self.updateActionAvailability()
                        presentDetachedZIPFailure(writeError, destination: url)
                        completion?(.failure(writeError))
                    default:
                        self.updateActionAvailability()
                        completion?(.failure(CancellationError()))
                    }
                    return
                }
                switch result {
                case .success(let saved):
                    self.packageURL = saved.url
                    self.packageDigestSHA256 = saved.digest
                    self.packageSelectionRevision = targetSelectionRev
                    self.clearOperationFailure()
                    self.setStatus(.key("ZIP prepared locally. Attach it on GitHub; it has not been uploaded.", tone: .success))
                    self.updateActionAvailability()
                    completion?(.success(saved.url))
                case .failure(is DestinationSupersededError):
                    // Another window took ownership of the destination while this window's operation stayed
                    // current: clear the Preparing status with an explicit terminal superseded message (H12-24).
                    self.setStatus(.key("Another save replaced that destination. Click Save Reproduction ZIP… to save to another location."))
                    self.updateActionAvailability()
                    completion?(.failure(CancellationError()))
                case .failure(let error as CancellationError):
                    if self.currentStatusKind == .key("Preparing ZIP…") {
                        self.setStatus(.key("Another save replaced that destination. Click Save Reproduction ZIP… to save to another location."))
                    }
                    self.updateActionAvailability()
                    completion?(.failure(error))
                case .failure(let error):
                    self.setStatus(.key("Could not prepare the ZIP. Remove resources, use a smaller sample, or choose another save location. Your report is preserved."))
                    self.recordOperationFailure(ErrorFeedback.capture(.general, error: error, stage: "material-package"))
                    self.updateActionAvailability()
                    completion?(.failure(error))
                }
            }
        }
    }

    @objc private func saveZIP() {
        guard !isChoosingDocument, !isValidatingResources else { return }
        // Merge any parent general-report redactions or diagnostics opt-out BEFORE packaging (H10-02).
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        guard let slot = activeSlot else {
            setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
            return
        }
        let modeName = (activeModeIndex == 1 && slot.provenance != "user-edited-fallback-sample") ? "document" : "sample"
        let includeDiag = include.state == .on
        draft.includeDiagnostics = includeDiag
        let diagReport = includeDiag ? draft.report : ""
        let incidentID = draft.incident.id
        let capturedSelectionRev = resourceSelectionRevision
        zipOperationRevision &+= 1
        let capturedOpRev = zipOperationRevision
        prepareZIPArbiter?.tryCancelBeforeCommit()
        let arbiter = ZIPCommitArbiter()
        prepareZIPArbiter = arbiter
        updateActionAvailability()
        setStatus(.key("Preparing ZIP…"))
        let capturedFormat = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.sourceFormat ?? FeedbackDocumentFormat.infer(from: slot.originalURL, displayName: slot.displayName))
            : FeedbackDocumentFormat.infer(from: slot.originalURL, displayName: slot.displayName)
        let capturedWindowScope: FeedbackPreviewWindowScope = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.windowScope ?? .full)
            : .full
        let capturedStartLineOffset: Int = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.startLineOffset ?? 0)
            : 0
        let capturedStartLineUnknown: Bool = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.startLineUnknown ?? false)
            : false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let prepared = Result {
                try FeedbackReproduction.prepare(
                    source: slot.text,
                    mode: modeName,
                    diagnostics: diagReport,
                    incident: incidentID,
                    originalURL: slot.originalURL,
                    resources: slot.resources,
                    provenance: slot.provenance + "-reviewable-editable-copy",
                    sourceFormat: capturedFormat,
                    windowScope: capturedWindowScope,
                    startLineOffset: capturedStartLineOffset,
                    startLineUnknown: capturedStartLineUnknown,
                    shouldCancel: { arbiter.isCancelled }
                )
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.prepareZIPArbiter === arbiter { self.prepareZIPArbiter = nil }
                guard !self.isClosed,
                      !self.isChoosingDocument,
                      self.zipOperationRevision == capturedOpRev,
                      self.resourceSelectionRevision == capturedSelectionRev else {
                    self.updateActionAvailability()
                    return
                }
                self.updateActionAvailability()
                switch prepared {
                case .failure(is CancellationError):
                    break
                case .failure(let error):
                    self.setStatus(.key("Could not prepare the ZIP. Remove resources, use a smaller sample, or choose another save location. Your report is preserved."))
                    self.recordOperationFailure(ErrorFeedback.capture(.general, error: error, stage: "material-package"))
                case .success(let package):
                    // Re-sync live parent edits before review so diagnostics removed during prepare are never saved (H10-02).
                    if self.syncFromLiveParent() {
                        self.setStatus(.key("Diagnostics updated in the report window. Review and click Save Reproduction ZIP… again."))
                        return
                    }
                    let summary = package.entries.map { "\($0.name) · \($0.data.count) bytes" }.joined(separator: "\n")
                    let alert = NSAlert(); alert.messageText = ErrorFeedback.text("Review Package Contents")
                    alert.informativeText = summary + "\n\n" + ErrorFeedback.text("References not included:") + " \(package.missing.count)\n" + package.missing.joined(separator: "\n")
                    alert.addButton(withTitle: ErrorFeedback.text("Save Reproduction ZIP…")); alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
                    guard alert.runModal() == .alertFirstButtonReturn,
                          !self.isClosed,
                          !self.isChoosingDocument,
                          self.zipOperationRevision == capturedOpRev,
                          self.resourceSelectionRevision == capturedSelectionRev,
                          !self.syncFromLiveParent() else {
                        self.setStatus(.none)
                        return
                    }
                    let panel = NSSavePanel(); panel.nameFieldStringValue = "FluxMarkdown-reproduction.zip"; panel.allowedFileTypes = ["zip"]
                    guard panel.runModal() == .OK,
                          let url = panel.url,
                          !self.isClosed,
                          !self.isChoosingDocument,
                          self.zipOperationRevision == capturedOpRev,
                          self.resourceSelectionRevision == capturedSelectionRev,
                          !self.syncFromLiveParent() else {
                        self.setStatus(.none)
                        return
                    }
                    self.writePackageAsync(to: url, package: package, expectedSelectionRevision: capturedSelectionRev)
                }
            }
        }
    }

    @objc private func showZIP() {
        guard !isChoosingDocument,
              !isValidatingResources,
              let url = packageURL,
              let expectedDigest = packageDigestSHA256,
              packageSelectionRevision == resourceSelectionRevision else {
            setStatus(.key("Save a ZIP first, then attach it from Finder."))
            return
        }
        let capturedSelectionRev = resourceSelectionRevision
        let revealer = fileRevealerForTesting ?? { target in
            NSWorkspace.shared.activateFileViewerSelecting([target])
        }
        // Verify on-disk ZIP digest off-main BEFORE revealing, preserving typed read errors and
        // attaching contextual failure controls on mismatch or read failure (H11-02, H13-27).
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: ZIPVerificationOutcome = {
                do {
                    let data = try BoundedFileReader.read(url, maxBytes: FeedbackAttachmentJob.maxArchiveBytes, rejectSymlink: true)
                    return FeedbackAttachmentClient.digest(data) == expectedDigest ? .valid : .changed
                } catch {
                    return .readFailed(error)
                }
            }()
            DispatchQueue.main.async {
                guard let self, !self.isClosed,
                      self.packageURL == url,
                      self.packageDigestSHA256 == expectedDigest,
                      self.resourceSelectionRevision == capturedSelectionRev else { return }
                switch outcome {
                case .valid:
                    revealer(url)
                case .changed:
                    self.packageURL = nil
                    self.packageDigestSHA256 = nil
                    self.packageSelectionRevision = 0
                    self.setStatus(.key("The saved ZIP file changed or is no longer available. Save a new ZIP before revealing it.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, reason: .invalidInput, stage: "material-zip-verify"))
                    self.updateActionAvailability()
                case .readFailed(let error):
                    self.packageURL = nil
                    self.packageDigestSHA256 = nil
                    self.packageSelectionRevision = 0
                    self.setStatus(.key("Could not read the saved ZIP file. Check permissions or save a new ZIP before revealing it.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: error, stage: "material-zip-verify"))
                    self.updateActionAvailability()
                }
            }
        }
    }

    @objc func openPage() {
        guard !isChoosingDocument, !isValidatingResources else { return }
        // Merge any parent general-report redactions, resets, or diagnostics opt-out BEFORE handing off (H10-02, H11-01).
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        guard let slot = activeSlot else {
            setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
            return
        }
        let modeName = (activeModeIndex == 1 && slot.provenance != "user-edited-fallback-sample") ? "document" : "sample"
        let includeDiag = include.state == .on
        handoffRevision &+= 1
        // Build an explicit immutable revisioned handoff snapshot instead of mutating a shared
        // draft in place behind an already-open IncidentReportWindow.
        let handoff = IncidentDraft(draft.incident)
        handoff.restoreNotes(draft.notes)
        handoff.textEditRevision = draft.textEditRevision
        handoff.diagnosticsEditRevision = draft.diagnosticsEditRevision
        handoff.diagnosticsContentRevision = draft.diagnosticsContentRevision
        handoff.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice
        handoff.includeDiagnostics = includeDiag
        handoff.customDiagnostics = draft.customDiagnostics
        handoff.includeDocument = true
        handoff.attachmentResources = slot.resources
        handoff.restoredUpload = false
        handoff.shareAttachment = false
        handoff.materialRevision = handoffRevision
        handoff.explicitMaterialSelection = true
        let handoffFormat = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.sourceFormat ?? FeedbackDocumentFormat.infer(from: slot.originalURL, displayName: slot.displayName))
            : FeedbackDocumentFormat.infer(from: slot.originalURL, displayName: slot.displayName)
        let handoffWindowScope: FeedbackPreviewWindowScope = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.windowScope ?? .full)
            : .full
        let handoffStartLineOffset: Int = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.startLineOffset ?? 0)
            : 0
        let handoffStartLineUnknown: Bool = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.startLineUnknown ?? false)
            : false
        handoff.materialContext = FeedbackMaterialContext(
            document: slot.text,
            sample: modeName == "sample" ? slot.text : sampleSlot.text,
            originalURL: slot.originalURL,
            provenance: slot.provenance,
            displayName: slot.displayName ?? ((modeName == "sample" ? "sample." : "document.") + handoffFormat.fileExtension),
            startLineOffset: handoffStartLineOffset,
            mode: modeName,
            sourceFormat: handoffFormat,
            windowScope: handoffWindowScope,
            startLineUnknown: handoffStartLineUnknown
        )
        reportHandler(handoff)
    }

    /// Enumerates all non-empty draft slots by name so Save Plain Text NEVER silently writes 0 bytes
    /// when the active slot is missing/empty (e.g. failed replacement document while an oversized
    /// sample remains populated in the inactive slot) (H15-14).
    private func populatedPlainTextCandidates() -> [(label: String, defaultFilename: String, text: String)] {
        commitCurrentEditorText()
        var out: [(label: String, defaultFilename: String, text: String)] = []
        if let active = activeSlot, !active.text.isEmpty {
            let name = active.displayName ?? (activeModeIndex == 1 ? "document.md" : "sample.md")
            out.append((label: name, defaultFilename: name, text: active.text))
        }
        if activeModeIndex != 0, !sampleSlot.text.isEmpty {
            let name = sampleSlot.displayName ?? "sample.md"
            out.append((label: ErrorFeedback.text("Failed fragment") + " (\(name))", defaultFilename: name, text: sampleSlot.text))
        }
        if activeModeIndex != 1, let doc = documentSlot, !doc.text.isEmpty {
            let name = doc.displayName ?? "document.md"
            out.append((label: ErrorFeedback.text("Complete document") + " (\(name))", defaultFilename: name, text: doc.text))
        }
        if let prev = previousDocumentSlot, !prev.text.isEmpty {
            let name = prev.displayName ?? "previous-document.md"
            out.append((label: ErrorFeedback.text("Restore Previous Document") + " (\(name))", defaultFilename: name, text: prev.text))
        }
        if let alt = alternateSnapshot {
            if !alt.sampleSlot.text.isEmpty {
                let name = alt.sampleSlot.displayName ?? "saved-sample.md"
                out.append((label: ErrorFeedback.text("Switch Saved Draft") + " (\(name))", defaultFilename: name, text: alt.sampleSlot.text))
            }
            if let altDoc = alt.documentSlot, !altDoc.text.isEmpty {
                let name = altDoc.displayName ?? "saved-document.md"
                out.append((label: ErrorFeedback.text("Switch Saved Draft") + " (\(name))", defaultFilename: name, text: altDoc.text))
            }
        }
        return out
    }

    /// Saves the selected draft text directly as plain UTF-8 Markdown independent of the 20 MiB
    /// upload ZIP budget. When the active slot is empty, explicitly offers populated inactive slot(s)
    /// by name and binds success text to the exact slot and revision saved (H13-12, H15-14).
    private func savePlainTextDraft(completion: ((Bool) -> Void)? = nil) {
        commitCurrentEditorText()
        let activeText = activeSlot?.text ?? ""
        let chosenCandidate: (label: String, defaultFilename: String, text: String)
        if !activeText.isEmpty {
            let name = activeSlot?.displayName ?? "FluxMarkdown-draft.md"
            chosenCandidate = (label: name, defaultFilename: name, text: activeText)
        } else {
            let populated = populatedPlainTextCandidates()
            guard !populated.isEmpty else {
                setStatus(.key("There is no draft text to save.", tone: .warning))
                completion?(false)
                return
            }
            if populated.count == 1 {
                chosenCandidate = populated[0]
            } else if let chooser = Self.choosePlainTextSlotForTesting {
                guard let idx = chooser(populated), populated.indices.contains(idx) else {
                    completion?(false)
                    return
                }
                chosenCandidate = populated[idx]
            } else if FeedbackPanelStyle.isRunningUnderXCTest {
                // Default to the largest populated draft in headless tests.
                chosenCandidate = populated.max(by: { $0.text.utf8.count < $1.text.utf8.count }) ?? populated[0]
            } else {
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = ErrorFeedback.text("Choose Draft to Save as Plain Text")
                alert.informativeText = ErrorFeedback.text("The active editor is empty, but other draft slots contain edits. Choose which draft to save.")
                for item in populated.prefix(3) {
                    alert.addButton(withTitle: item.label)
                }
                alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
                let resp = alert.runModal()
                let idx = resp.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                guard idx >= 0 && idx < min(3, populated.count) else {
                    completion?(false)
                    return
                }
                chosenCandidate = populated[idx]
            }
        }
        let text = chosenCandidate.text
        let savedSlotLabel = chosenCandidate.label
        let defaultName = chosenCandidate.defaultFilename
        let destination: URL?
        if let provider = savePlainTextDestinationProviderForTesting {
            destination = provider()
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = defaultName
            destination = panel.runModal() == .OK ? panel.url : nil
        }
        guard let url = destination else {
            completion?(false)
            return
        }
        plainTextSaveAttemptID &+= 1
        let capturedSaveAttempt = plainTextSaveAttemptID
        let capturedSelectionRev = resourceSelectionRevision
        let capturedErrorRev = operationFailureRevision
        let writer = plainTextFileWriterForTesting ?? { body, dest in
            try PrivateFileWriter.writeAtomic(Data(body.utf8), to: dest)
        }
        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithOutcome(to: url) { [weak self] isSuperseded, done in
            guard !isSuperseded() else {
                done(.superseded)
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let writeResult = Result { try writer(text, url) }
            switch writeResult {
            case .success:
                done(.succeeded)
            case .failure:
                done(.failed)
            }
            DispatchQueue.main.async {
                guard let self else {
                    completion?(false)
                    return
                }
                let isLatestAttempt = !self.isClosed && self.plainTextSaveAttemptID == capturedSaveAttempt
                switch writeResult {
                case .success:
                    // Preserve any newer failure (e.g. failed document choice) and bind success text
                    // to the exact slot and revision saved (H14-15, H15-14).
                    if isLatestAttempt && self.operationFailureRevision == capturedErrorRev {
                        if self.resourceSelectionRevision == capturedSelectionRev {
                            self.clearOperationFailure()
                            let base = ErrorFeedback.text("Saved draft text locally.")
                            self.setStatus(.literal("\(base) (\(savedSlotLabel))", tone: .success))
                        } else {
                            self.setStatus(.key("Saved previous draft snapshot locally. Current edits are not in that file."))
                        }
                    }
                    completion?(true)
                case .failure(let error):
                    if isLatestAttempt {
                        self.setStatus(.key("Could not save the draft text. Choose another save location or keep this window open.", tone: .error))
                        self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: error, stage: "material-plain-save"))
                    }
                    completion?(false)
                }
            }
        }
    }

    private func probeCanOfferZIPOffMain(
        completion: @escaping (Bool) -> Void
    ) {
        if let customProbe = Self.resourceBudgetProbeForTesting {
            let timeout = Self.resourceBudgetProbeTimeoutForTesting ?? 0.35
            let lock = NSLock()
            var settled = false
            let timer = DispatchWorkItem {
                lock.lock()
                let first = !settled
                settled = true
                lock.unlock()
                if first { completion(false) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.02, timeout), execute: timer)
            DispatchQueue.global(qos: .userInitiated).async {
                let fits = customProbe()
                DispatchQueue.main.async {
                    timer.cancel()
                    lock.lock()
                    let first = !settled
                    settled = true
                    lock.unlock()
                    if first { completion(fits) }
                }
            }
            return
        }
        guard let slot = activeSlot, !slot.text.isEmpty else {
            completion(false)
            return
        }
        let modeName = (activeModeIndex == 1 && slot.provenance != "user-edited-fallback-sample") ? "document" : "sample"
        let includeDiag = include.state == .on
        let diagReport = includeDiag ? draft.report : ""
        let limit = Self.zipInputLimitForTesting ?? FeedbackReproduction.inputLimit
        // Fast pure-memory rejection before touching any external resource volume!
        if slot.text.utf8.count + diagReport.utf8.count >= limit {
            completion(false)
            return
        }
        let incidentID = draft.incident.id
        let timeout = Self.resourceBudgetProbeTimeoutForTesting ?? 0.35
        let lock = NSLock()
        var settled = false
        let timer = DispatchWorkItem {
            lock.lock()
            let first = !settled
            settled = true
            lock.unlock()
            // Never block Keep Open / Save Plain Text waiting on a stalled resource volume (H15-16).
            if first { completion(false) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.02, timeout), execute: timer)
        let budgetFormat = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.sourceFormat ?? FeedbackDocumentFormat.infer(from: slot.originalURL, displayName: slot.displayName))
            : FeedbackDocumentFormat.infer(from: slot.originalURL, displayName: slot.displayName)
        let budgetWindowScope: FeedbackPreviewWindowScope = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.windowScope ?? .full)
            : .full
        let budgetStartLineOffset: Int = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.startLineOffset ?? 0)
            : 0
        let budgetStartLineUnknown: Bool = (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
            ? (draft.materialContext?.startLineUnknown ?? false)
            : false
        DispatchQueue.global(qos: .userInitiated).async {
            let fits = FeedbackReproduction.fitsWithinPackageBudget(
                source: slot.text,
                mode: modeName,
                diagnostics: diagReport,
                incident: incidentID,
                originalURL: slot.originalURL,
                resources: slot.resources,
                provenance: slot.provenance + "-reviewable-editable-copy",
                sourceFormat: budgetFormat,
                windowScope: budgetWindowScope,
                startLineOffset: budgetStartLineOffset,
                startLineUnknown: budgetStartLineUnknown,
                limit: limit
            )
            DispatchQueue.main.async {
                timer.cancel()
                lock.lock()
                let first = !settled
                settled = true
                lock.unlock()
                if first { completion(fits) }
            }
        }
    }

    private func presentOversizedCloseRecovery(offerZIP: Bool, capturedRevision: UInt64) {
        guard !isClosed, resourceSelectionRevision == capturedRevision else { return }
        let hasPopulatedText = !populatedPlainTextCandidates().isEmpty
        let offerPlainText = hasPopulatedText || !offerZIP
        Self.lastOversizedCloseOfferedZIPForTesting = offerZIP
        Self.lastOversizedCloseOfferedPlainTextForTesting = offerPlainText
        let choice: OversizedCloseChoice
        if let hook = Self.confirmOversizedCloseAlertForTesting {
            choice = hook(self)
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = ErrorFeedback.text("Reproduction materials are too large to archive automatically")
            if offerZIP {
                alert.informativeText = ErrorFeedback.text("Save a Reproduction ZIP or plain text first, keep this window open, or close and discard these oversized edits.")
                alert.addButton(withTitle: ErrorFeedback.text("Keep Open"))
                alert.addButton(withTitle: ErrorFeedback.text("Save Reproduction ZIP…"))
                alert.addButton(withTitle: ErrorFeedback.text("Save Plain Text…"))
                alert.addButton(withTitle: ErrorFeedback.text("Discard Edits"))
                switch alert.runModal() {
                case .alertSecondButtonReturn: choice = .saveZIP
                case .alertThirdButtonReturn: choice = .savePlainText
                case NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1): choice = .discardAndClose
                default: choice = .keepOpen
                }
            } else {
                alert.informativeText = ErrorFeedback.text("This selection exceeds the 20 MB ZIP limit. Save the active draft as plain text, keep this window open, or discard edits.")
                alert.addButton(withTitle: ErrorFeedback.text("Keep Open"))
                alert.addButton(withTitle: ErrorFeedback.text("Save Plain Text…"))
                alert.addButton(withTitle: ErrorFeedback.text("Discard Edits"))
                switch alert.runModal() {
                case .alertSecondButtonReturn: choice = .savePlainText
                case .alertThirdButtonReturn: choice = .discardAndClose
                default: choice = .keepOpen
                }
            }
        }
        switch choice {
        case .keepOpen:
            pendingCloseDisposition = .none
        case .saveZIP:
            pendingCloseDisposition = .none
            DispatchQueue.main.async { [weak self] in self?.saveZIP() }
        case .savePlainText:
            pendingCloseDisposition = .none
            DispatchQueue.main.async { [weak self] in self?.savePlainTextDraft() }
        case .discardAndClose:
            // Record explicit one-shot discard disposition and retire any older RAM/disk copy off-main
            // so `windowWillClose` never writes discarded content back to disk (H13-11, H15-16).
            pendingCloseDisposition = .discard
            hasProtectedUnreadableSpill = false
            hasSpillConflict = false
            Self.spillProtectionByIncident.removeValue(forKey: draft.incident.id)
            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: draft.incident.id)
            Self.preservedStates.removeValue(forKey: draft.incident.id)
            Self.preservedOrder.removeAll { $0 == draft.incident.id }
            Self.scheduleRemoveSpillFilesAsync(for: draft.incident.id, primary: true, secondary: true, dir: Self.spillDirectory)
            window?.close()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if pendingCloseDisposition == .alreadyPreserved || pendingCloseDisposition == .discard {
            return true
        }
        if isSpillSaveInFlight {
            return false
        }
        pendingCloseDisposition = .none
        let state = currentPreservedStateSnapshot()
        guard state.approximateByteSize > Self.maxPreservedByteBudget else {
            return true
        }
        // H15-16: Veto immediate close while spilling asynchronously on `spillIOQueue` so encoding,
        // directory enumeration, quota verification, and disk writes NEVER block the main event loop.
        // Recheck `resourceSelectionRevision` on completion before closing so concurrent edits survive!
        isSpillSaveInFlight = true
        let id = draft.incident.id
        let capturedRevision = resourceSelectionRevision
        let protectPrimary = hasProtectedUnreadableSpill || hasSpillConflict || Self.hasProtectedSpill(for: id)
        let dir = Self.spillDirectory
        let maxEntry = Self.maxSpillEntryBytes
        let maxTotal = Self.maxSpillTotalBytes
        let redundancy = Self.captureQuotaRedundancySnapshot(writingIncidentID: id, preserveProtectedPrimary: protectPrimary)
        let reader = Self.spillFileReaderForTesting
        let writer = Self.spillFileWriterForTesting
        let remover = Self.spillFileRemoverForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        setStatus(.key("Preparing current document…"))

        Self.spillIOQueue.async { [weak self] in
            let wrote = Self.writeSpillStateOnWorker(
                state,
                for: id,
                preserveProtectedPrimary: protectPrimary,
                dir: dir,
                maxEntryBytes: maxEntry,
                maxTotalBytes: maxTotal,
                redundancy: redundancy,
                reader: reader,
                writer: writer,
                remover: remover,
                enumerator: enumerator
            )
            if wrote && !protectPrimary {
                let secURL = dir.appendingPathComponent(Self.spillFilename(for: id, slot: .secondary))
                let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
                try? effectiveRemover(secURL)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isSpillSaveInFlight = false
                guard !self.isClosed else { return }
                if wrote {
                    Self.preservedStates.removeValue(forKey: id)
                    Self.preservedOrder.removeAll { $0 == id }
                    if self.resourceSelectionRevision == capturedRevision {
                        self.pendingCloseDisposition = .alreadyPreserved
                        sender.close()
                    } else {
                        // User edited while spill was in flight: keep window open so newer edits survive!
                        self.setStatus(.none)
                    }
                    return
                }
                self.setStatus(.none)
                guard self.resourceSelectionRevision == capturedRevision else { return }
                self.probeCanOfferZIPOffMain { [weak self] offerZIP in
                    self?.presentOversizedCloseRecovery(offerZIP: offerZIP, capturedRevision: capturedRevision)
                }
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        let disposition = pendingCloseDisposition
        pendingCloseDisposition = .none
        switch disposition {
        case .alreadyPreserved:
            break
        case .discard:
            Self.spillProtectionByIncident.removeValue(forKey: draft.incident.id)
            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: draft.incident.id)
            Self.preservedStates.removeValue(forKey: draft.incident.id)
            Self.preservedOrder.removeAll { $0 == draft.incident.id }
            Self.scheduleRemoveSpillFilesAsync(for: draft.incident.id, primary: true, secondary: true, dir: Self.spillDirectory)
        case .none:
            preserveSlotsAsyncOnClose()
        }
        isClosed = true
        isChoosingDocument = false
        clearBusyDocumentStatus()
        validatingResourceSelectionRevision = nil
        activeDocumentChooseToken &+= 1
        resourceSelectionRevision &+= 1
        // Only cancel pre-confirmation ZIP preparation on close; let an already-confirmed
        // post-Save-Panel immutable file write finish independently via DestinationPublicationQueue (H14-13).
        invalidatePendingZIP(clearStatusMessage: false, cancelConfirmedWrite: false)
        // Release closed window controller immediately after archiving slots so burst opens never leak memory (H11-20).
        if Self.retained[draft.incident.id] === self {
            Self.retained.removeValue(forKey: draft.incident.id)
            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: draft.incident.id)
        }
    }
}
