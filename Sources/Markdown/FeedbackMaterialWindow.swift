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
        var sourceFormat: FeedbackDocumentFormat? = nil
        var windowScope: FeedbackPreviewWindowScope? = nil
        var startLineOffset: Int? = nil
        var startLineUnknown: Bool? = nil

        func matchesExactBytes(of other: MaterialSlot) -> Bool {
            let nameEqual: Bool
            switch (displayName, other.displayName) {
            case let (l?, r?): nameEqual = l.utf8.elementsEqual(r.utf8)
            case (nil, nil): nameEqual = true
            default: nameEqual = false
            }
            return text.utf8.elementsEqual(other.text.utf8)
                && originalURL == other.originalURL
                && provenance.utf8.elementsEqual(other.provenance.utf8)
                && nameEqual
                && resources == other.resources
                && sourceFormat == other.sourceFormat
                && windowScope == other.windowScope
                && startLineOffset == other.startLineOffset
                && startLineUnknown == other.startLineUnknown
        }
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
    /// close & reopen without dropping inactive edits or clobbering `previousDocumentSlot` (H15-07, H16-03).
    struct RetainedConflictSnapshot: Equatable, Codable {
        var id: UUID = UUID()
        var sampleSlot: MaterialSlot
        var documentSlot: MaterialSlot?
        var previousDocumentSlot: MaterialSlot?
        var activeModeIndex: Int
        var includeDiagnostics: Bool
        var diagnosticsEditRevision: UInt64
        var diagnosticsContentRevision: UInt64
        var explicitDiagnosticsChoice: Bool
        var userEditedDiagnostics: Bool
        var customDiagnostics: String?
        var notes: String
        var textEditRevision: UInt64
        /// True when `notes` was automatically copied from the parent general report when displacing
        /// a document slot (rather than independently preserved via Keep Both conflict resolution) (H34-01).
        var notesCopiedFromParent: Bool = false

        enum CodingKeys: String, CodingKey {
            case id, sampleSlot, documentSlot, previousDocumentSlot, activeModeIndex, includeDiagnostics
            case diagnosticsEditRevision, diagnosticsContentRevision, explicitDiagnosticsChoice, userEditedDiagnostics
            case customDiagnostics, notes, textEditRevision, notesCopiedFromParent
        }

        init(
            id: UUID = UUID(),
            sampleSlot: MaterialSlot,
            documentSlot: MaterialSlot?,
            previousDocumentSlot: MaterialSlot?,
            activeModeIndex: Int,
            includeDiagnostics: Bool,
            diagnosticsEditRevision: UInt64,
            diagnosticsContentRevision: UInt64,
            explicitDiagnosticsChoice: Bool,
            userEditedDiagnostics: Bool = false,
            customDiagnostics: String?,
            notes: String,
            textEditRevision: UInt64,
            notesCopiedFromParent: Bool = false
        ) {
            self.id = id
            self.sampleSlot = sampleSlot
            self.documentSlot = documentSlot
            self.previousDocumentSlot = previousDocumentSlot
            self.activeModeIndex = activeModeIndex
            self.includeDiagnostics = includeDiagnostics
            self.diagnosticsEditRevision = diagnosticsEditRevision
            self.diagnosticsContentRevision = diagnosticsContentRevision
            self.explicitDiagnosticsChoice = explicitDiagnosticsChoice
            self.userEditedDiagnostics = userEditedDiagnostics
            self.customDiagnostics = customDiagnostics
            self.notes = notes
            self.textEditRevision = textEditRevision
            self.notesCopiedFromParent = notesCopiedFromParent
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            sampleSlot = try c.decode(MaterialSlot.self, forKey: .sampleSlot)
            documentSlot = try c.decodeIfPresent(MaterialSlot.self, forKey: .documentSlot)
            previousDocumentSlot = try c.decodeIfPresent(MaterialSlot.self, forKey: .previousDocumentSlot)
            activeModeIndex = try c.decode(Int.self, forKey: .activeModeIndex)
            includeDiagnostics = try c.decode(Bool.self, forKey: .includeDiagnostics)
            diagnosticsEditRevision = try c.decode(UInt64.self, forKey: .diagnosticsEditRevision)
            diagnosticsContentRevision = try c.decode(UInt64.self, forKey: .diagnosticsContentRevision)
            explicitDiagnosticsChoice = try c.decode(Bool.self, forKey: .explicitDiagnosticsChoice)
            userEditedDiagnostics = try c.decodeIfPresent(Bool.self, forKey: .userEditedDiagnostics) ?? false
            customDiagnostics = try c.decodeIfPresent(String.self, forKey: .customDiagnostics)
            notes = try c.decode(String.self, forKey: .notes)
            textEditRevision = try c.decode(UInt64.self, forKey: .textEditRevision)
            notesCopiedFromParent = try c.decodeIfPresent(Bool.self, forKey: .notesCopiedFromParent) ?? false
        }

        var approximateByteSize: Int {
            sampleSlot.text.utf8.count
                + (documentSlot?.text.utf8.count ?? 0)
                + (previousDocumentSlot?.text.utf8.count ?? 0)
                + (customDiagnostics?.utf8.count ?? 0)
                + notes.utf8.count
        }

        func matchesContent(of other: RetainedConflictSnapshot) -> Bool {
            let docMatches: Bool
            switch (documentSlot, other.documentSlot) {
            case let (l?, r?): docMatches = l.matchesExactBytes(of: r)
            case (nil, nil): docMatches = true
            default: docMatches = false
            }
            let prevMatches: Bool
            switch (previousDocumentSlot, other.previousDocumentSlot) {
            case let (l?, r?): prevMatches = l.matchesExactBytes(of: r)
            case (nil, nil): prevMatches = true
            default: prevMatches = false
            }
            let diagMatches: Bool
            switch (customDiagnostics, other.customDiagnostics) {
            case let (l?, r?): diagMatches = l.utf8.elementsEqual(r.utf8)
            case (nil, nil): diagMatches = true
            default: diagMatches = false
            }
            return sampleSlot.matchesExactBytes(of: other.sampleSlot)
                && docMatches
                && prevMatches
                && activeModeIndex == other.activeModeIndex
                && includeDiagnostics == other.includeDiagnostics
                && diagMatches
                && notes.utf8.elementsEqual(other.notes.utf8)
        }

        /// R47 Host F-04: Full behavioral and provenance equivalence used for recovery candidate
        /// deduplication, Keep Both preservation, and duplicate-cleanup verification so states
        /// with identical visible bytes but different revisions, explicit diagnostics choices,
        /// user-edit flags, or independent-note provenance are never collapsed or deleted.
        func matchesRecoveryIdentity(of other: RetainedConflictSnapshot) -> Bool {
            matchesContent(of: other)
                && diagnosticsEditRevision == other.diagnosticsEditRevision
                && diagnosticsContentRevision == other.diagnosticsContentRevision
                && explicitDiagnosticsChoice == other.explicitDiagnosticsChoice
                && userEditedDiagnostics == other.userEditedDiagnostics
                && textEditRevision == other.textEditRevision
                && notesCopiedFromParent == other.notesCopiedFromParent
        }
    }

    internal struct PreservedMaterialState: Codable {
        var stateVersion: UUID? = nil
        var activeSnapshotID: UUID? = nil
        var liveParentOwnerSnapshotID: UUID? = nil
        var sampleSlot: MaterialSlot
        var documentSlot: MaterialSlot?
        var previousDocumentSlot: MaterialSlot?
        var activeModeIndex: Int
        var includeDiagnostics: Bool
        var diagnosticsEditRevision: UInt64
        var diagnosticsContentRevision: UInt64
        var explicitDiagnosticsChoice: Bool
        var userEditedDiagnostics: Bool
        var customDiagnostics: String?
        var notes: String
        var textEditRevision: UInt64
        /// True when `notes` was automatically copied/synced from the parent general report rather
        /// than retained as an independent Keep Both version (R40 F-01).
        var notesCopiedFromParent: Bool = true
        var alternateSnapshot: RetainedConflictSnapshot? = nil
        var additionalAlternates: [RetainedConflictSnapshot] = []

        enum CodingKeys: String, CodingKey {
            case stateVersion, activeSnapshotID, liveParentOwnerSnapshotID, sampleSlot, documentSlot, previousDocumentSlot
            case activeModeIndex, includeDiagnostics, diagnosticsEditRevision, diagnosticsContentRevision
            case explicitDiagnosticsChoice, userEditedDiagnostics, customDiagnostics, notes, textEditRevision, notesCopiedFromParent
            case alternateSnapshot, additionalAlternates
        }

        init(
            stateVersion: UUID? = nil,
            activeSnapshotID: UUID? = nil,
            liveParentOwnerSnapshotID: UUID? = nil,
            sampleSlot: MaterialSlot,
            documentSlot: MaterialSlot?,
            previousDocumentSlot: MaterialSlot?,
            activeModeIndex: Int,
            includeDiagnostics: Bool,
            diagnosticsEditRevision: UInt64,
            diagnosticsContentRevision: UInt64,
            explicitDiagnosticsChoice: Bool,
            userEditedDiagnostics: Bool = false,
            customDiagnostics: String?,
            notes: String,
            textEditRevision: UInt64,
            notesCopiedFromParent: Bool = true,
            alternateSnapshot: RetainedConflictSnapshot? = nil,
            additionalAlternates: [RetainedConflictSnapshot] = []
        ) {
            self.stateVersion = stateVersion
            self.activeSnapshotID = activeSnapshotID
            self.liveParentOwnerSnapshotID = liveParentOwnerSnapshotID
            self.sampleSlot = sampleSlot
            self.documentSlot = documentSlot
            self.previousDocumentSlot = previousDocumentSlot
            self.activeModeIndex = activeModeIndex
            self.includeDiagnostics = includeDiagnostics
            self.diagnosticsEditRevision = diagnosticsEditRevision
            self.diagnosticsContentRevision = diagnosticsContentRevision
            self.explicitDiagnosticsChoice = explicitDiagnosticsChoice
            self.userEditedDiagnostics = userEditedDiagnostics
            self.customDiagnostics = customDiagnostics
            self.notes = notes
            self.textEditRevision = textEditRevision
            self.notesCopiedFromParent = notesCopiedFromParent
            self.alternateSnapshot = alternateSnapshot
            self.additionalAlternates = additionalAlternates
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            stateVersion = try c.decodeIfPresent(UUID.self, forKey: .stateVersion)
            activeSnapshotID = try c.decodeIfPresent(UUID.self, forKey: .activeSnapshotID)
            liveParentOwnerSnapshotID = try c.decodeIfPresent(UUID.self, forKey: .liveParentOwnerSnapshotID)
            sampleSlot = try c.decode(MaterialSlot.self, forKey: .sampleSlot)
            documentSlot = try c.decodeIfPresent(MaterialSlot.self, forKey: .documentSlot)
            previousDocumentSlot = try c.decodeIfPresent(MaterialSlot.self, forKey: .previousDocumentSlot)
            activeModeIndex = try c.decode(Int.self, forKey: .activeModeIndex)
            includeDiagnostics = try c.decode(Bool.self, forKey: .includeDiagnostics)
            diagnosticsEditRevision = try c.decode(UInt64.self, forKey: .diagnosticsEditRevision)
            diagnosticsContentRevision = try c.decode(UInt64.self, forKey: .diagnosticsContentRevision)
            explicitDiagnosticsChoice = try c.decode(Bool.self, forKey: .explicitDiagnosticsChoice)
            userEditedDiagnostics = try c.decodeIfPresent(Bool.self, forKey: .userEditedDiagnostics) ?? false
            customDiagnostics = try c.decodeIfPresent(String.self, forKey: .customDiagnostics)
            notes = try c.decode(String.self, forKey: .notes)
            textEditRevision = try c.decode(UInt64.self, forKey: .textEditRevision)
            if let decodedCopied = try c.decodeIfPresent(Bool.self, forKey: .notesCopiedFromParent) {
                notesCopiedFromParent = decodedCopied
            } else if let ownerID = liveParentOwnerSnapshotID, let activeID = activeSnapshotID {
                notesCopiedFromParent = (ownerID == activeID)
            } else {
                notesCopiedFromParent = true
            }
            alternateSnapshot = try c.decodeIfPresent(RetainedConflictSnapshot.self, forKey: .alternateSnapshot)
            additionalAlternates = try c.decodeIfPresent([RetainedConflictSnapshot].self, forKey: .additionalAlternates) ?? []
        }

        var allAlternates: [RetainedConflictSnapshot] {
            var out: [RetainedConflictSnapshot] = []
            if let alternateSnapshot { out.append(alternateSnapshot) }
            out.append(contentsOf: additionalAlternates)
            return out
        }

        /// Resolves the snapshot owning the parent report (`liveParentOwnerSnapshotID`), keeping
        /// active editor selection B separate from recorded parent owner A on rotated Keep Both
        /// restores (R41 F-08).
        func parentOwnerSnapshot() -> RetainedConflictSnapshot {
            let active = asConflictSnapshot()
            guard let ownerID = liveParentOwnerSnapshotID else {
                return active
            }
            if ownerID == active.id {
                return active
            }
            if let alt = allAlternates.first(where: { $0.id == ownerID }) {
                return alt
            }
            return active
        }

        /// Normalized parent-owner slot index (`nil` when active snapshot owns parent; otherwise
        /// the 0-based index inside `allAlternates`) for value-based equivalence checks (R45 Host F-05).
        func normalizedParentOwnerAlternateIndex() -> Int? {
            guard let ownerID = liveParentOwnerSnapshotID else { return nil }
            if let activeID = activeSnapshotID, ownerID == activeID { return nil }
            return allAlternates.firstIndex(where: { $0.id == ownerID })
        }

        /// Unified value-based equivalence comparing primary content, ordered alternates, AND
        /// normalized parent-owner slot mapping across backing checks and termination rereads (R45 Host F-05).
        func matchesContentAndParentOwner(of other: PreservedMaterialState) -> Bool {
            normalizedParentOwnerAlternateIndex() == other.normalizedParentOwnerAlternateIndex()
                && asConflictSnapshot().matchesContent(of: other.asConflictSnapshot())
                && allAlternates.count == other.allAlternates.count
                && zip(allAlternates, other.allAlternates).allSatisfy { $0.matchesContent(of: $1) }
        }

        /// R47 Host F-04: Full behavioral, revision, provenance, and parent-owner equivalence for
        /// recovery candidate deduplication and duplicate-file cleanup eligibility.
        func matchesRecoveryIdentityAndParentOwner(of other: PreservedMaterialState) -> Bool {
            normalizedParentOwnerAlternateIndex() == other.normalizedParentOwnerAlternateIndex()
                && asConflictSnapshot().matchesRecoveryIdentity(of: other.asConflictSnapshot())
                && allAlternates.count == other.allAlternates.count
                && zip(allAlternates, other.allAlternates).allSatisfy { $0.matchesRecoveryIdentity(of: $1) }
        }

        var approximateByteSize: Int {
            sampleSlot.text.utf8.count
                + (documentSlot?.text.utf8.count ?? 0)
                + (previousDocumentSlot?.text.utf8.count ?? 0)
                + (customDiagnostics?.utf8.count ?? 0)
                + notes.utf8.count
                + allAlternates.reduce(0) { $0 + $1.approximateByteSize }
        }

        func asConflictSnapshot() -> RetainedConflictSnapshot {
            RetainedConflictSnapshot(
                id: activeSnapshotID ?? stateVersion ?? UUID(),
                sampleSlot: sampleSlot,
                documentSlot: documentSlot,
                previousDocumentSlot: previousDocumentSlot,
                activeModeIndex: activeModeIndex,
                includeDiagnostics: includeDiagnostics,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                userEditedDiagnostics: userEditedDiagnostics,
                customDiagnostics: customDiagnostics,
                notes: notes,
                textEditRevision: textEditRevision,
                notesCopiedFromParent: notesCopiedFromParent
            )
        }

        /// Returns the primary snapshot PLUS every retained alternate snapshot without dropping
        /// distinct content that happens to share an older snapshot ID (H16-03, H17-01).
        func allDistinctSnapshots() -> [RetainedConflictSnapshot] {
            var list: [RetainedConflictSnapshot] = [asConflictSnapshot()]
            for var alt in allAlternates {
                if list.contains(where: { $0.matchesRecoveryIdentity(of: alt) }) { continue }
                if list.contains(where: { $0.id == alt.id }) {
                    alt.id = UUID()
                }
                list.append(alt)
            }
            return list
        }
    }

    private struct PersistedEditFingerprint: Equatable {
        let resourceSelectionRevision: UInt64
        let includeDiagnostics: Bool
        let diagnosticsEditRevision: UInt64
        let diagnosticsContentRevision: UInt64
        let textEditRevision: UInt64
        /// R44 Host F-03: Digest covering `liveParentOwnerSnapshotID` and ALL retained alternates
        /// (notes, diagnostics, flags, and revisions) so parent edits targeting an inactive draft
        /// always invalidate an in-flight close spill save before quit can approve it.
        let alternatesAndOwnerSignature: String
    }

    struct PendingSiblingCleanupItem: Equatable {
        let url: URL
        let filename: String
        let byteSize: Int
        let errorDescription: String
        let expectedStateVersion: UUID?
        let expectedFileRevision: BoundedFileReader.FileRevisionSnapshot?
        let survivorURL: URL?
        let survivorExpectedStateVersion: UUID?
        let survivorExpectedFileRevision: BoundedFileReader.FileRevisionSnapshot?

        init(
            url: URL,
            filename: String,
            byteSize: Int,
            errorDescription: String,
            expectedStateVersion: UUID? = nil,
            expectedFileRevision: BoundedFileReader.FileRevisionSnapshot? = nil,
            survivorURL: URL? = nil,
            survivorExpectedStateVersion: UUID? = nil,
            survivorExpectedFileRevision: BoundedFileReader.FileRevisionSnapshot? = nil
        ) {
            self.url = url
            self.filename = filename
            self.byteSize = byteSize
            self.errorDescription = errorDescription
            self.expectedStateVersion = expectedStateVersion
            self.expectedFileRevision = expectedFileRevision
            self.survivorURL = survivorURL
            self.survivorExpectedStateVersion = survivorExpectedStateVersion
            self.survivorExpectedFileRevision = survivorExpectedFileRevision
        }
    }

    private struct RetirableSpillIdentity: Equatable {
        let stateVersion: UUID?
        let fileRevision: BoundedFileReader.FileRevisionSnapshot?
    }

    private enum RetirableVerification {
        case matches
        case absent
        case divergedOrUnreadable
    }

    /// Thread-safe cancellation handle shared between `unwindStalledDiscard` on main and the
    /// queued worker so a timed-out discard never enumerates or mutates replacement files (`H25-02`).
    private final class DiscardAttemptHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var _cancelled = false

        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return _cancelled
        }

        func cancel() {
            lock.lock()
            _cancelled = true
            lock.unlock()
        }
    }

    enum BackingFileDivergence: Equatable {
        case replaced(filename: String)
        case deleted(filename: String)
        case unreadable(filename: String)
    }

    enum BackingDivergenceChoice: Equatable {
        case saveCurrentCopy
        case keepOpen
        case acceptExternalDeletion
    }

    private enum SpillWriteOutcome {
        case succeeded(
            url: URL,
            fileRevision: BoundedFileReader.FileRevisionSnapshot?,
            committedIrrevocably: Bool,
            failedRetirements: [PendingSiblingCleanupItem],
            unexpectedSiblings: [String]
        )
        case entryTooLarge
        case quotaExceeded
        case ioFailed(Error)
        case superseded
    }

    private enum ZIPBudgetProbeOutcome {
        case fits
        case exceedsLimit
        case emptyActiveSelection
        case indeterminate(Error?)
    }

    /// Independent cross-lifetime tracker of exact protected/unreadable/conflicting disk spill
    /// filenames and uncertain directory-inventory state so closing & reopening a fallback NEVER
    /// clears protection or overwrites an uninspected primary or secondary file (H15-04, H15-05, H15-06, H16-02, H22-03).
    private struct SpillProtectionRecord {
        var protectedFilenames: Set<String> = []
        var hasUncertainDirectoryInventory: Bool = false
        var lastError: Error? = nil
    }

    private struct QuotaRedundancySnapshot {
        let protectedFilenames: Set<String>
        let backedVersionByFilename: [String: UUID]
        let backedVersionByIncidentPrefix: [String: UUID]
    }

    /// Re-localizable descriptor for plain-text draft slots so switching UI language while the
    /// materials window is open re-localizes both the status line and the slot role label (H18-22).
    struct PlainTextSlotDescriptor: Equatable {
        enum Kind: Equatable {
            case active
            case inactiveSample
            case inactiveDocument
            case previousDocument
            case alternate(index: Int, totalCount: Int, roleKey: String)
        }
        let kind: Kind
        let filename: String
        var disambiguationIndex: Int? = nil

        func localizedLabel() -> String {
            let base: String
            switch kind {
            case .active:
                base = filename
            case .inactiveSample:
                base = ErrorFeedback.text("Failed fragment") + " (\(filename))"
            case .inactiveDocument:
                base = ErrorFeedback.text("Complete document") + " (\(filename))"
            case .previousDocument:
                base = ErrorFeedback.text("Restore Previous Document") + " (\(filename))"
            case .alternate(let index, let totalCount, let roleKey):
                let versionSuffix = totalCount > 1 ? " #\(index + 1)" : ""
                base = ErrorFeedback.text("Switch Saved Draft") + "\(versionSuffix) — " + ErrorFeedback.text(roleKey) + " (\(filename))"
            }
            if let n = disambiguationIndex {
                return "\(base) (\(n))"
            }
            return base
        }
    }

    private enum StatusMessageKind: Equatable {
        case none
        case preparingDocument
        case key(String, tone: FeedbackStatusBanner.Tone = .warning)
        case fallbackKeptSeparate
        case savedPlainText(PlainTextSlotDescriptor, tone: FeedbackStatusBanner.Tone = .success)
        case literal(String, tone: FeedbackStatusBanner.Tone = .success)
    }

    private enum SpillConflictBannerState: Equatable {
        case scanFailed
        case unreadableData
        case conflict(diskCount: Int, hasUnsavedLocalEdit: Bool)
        case pendingCleanup(count: Int)
    }

    /// Formats byte counts using a locale-aware `MeasurementFormatter` honoring FluxMarkdown's
    /// active UI language override rather than hard-coding English `"bytes"` (H18-22).
    struct SpillRestoreVersionChoice {
        let filename: String
        let preview: String
        let sampleText: String
        let documentText: String?
        let approximateByteSize: Int
    }

    static func formattedByteCount(_ byteCount: Int, languagePreference: String? = nil) -> String {
        let clamped = max(0, byteCount)
        let pref = languagePreference ?? ErrorFeedback.preferenceProvider().cachedUILanguage
        let localeIdentifier: String = {
            if pref != "system", !pref.isEmpty {
                return pref
            }
            return Locale.current.identifier
        }()
        let formatter = MeasurementFormatter()
        formatter.locale = Locale(identifier: localeIdentifier)
        formatter.unitOptions = .providedUnit
        formatter.unitStyle = .medium
        let numberFormatter = NumberFormatter()
        numberFormatter.locale = formatter.locale
        numberFormatter.maximumFractionDigits = 1
        numberFormatter.minimumFractionDigits = 0
        formatter.numberFormatter = numberFormatter
        if clamped < 1000 {
            return formatter.string(from: Measurement(value: Double(clamped), unit: UnitInformationStorage.bytes))
        } else if clamped < 1_000_000 {
            return formatter.string(from: Measurement(value: Double(clamped) / 1000.0, unit: UnitInformationStorage.kilobytes))
        } else {
            return formatter.string(from: Measurement(value: Double(clamped) / 1_000_000.0, unit: UnitInformationStorage.megabytes))
        }
    }

    private enum SpillLoadOutcome {
        case absent
        case restored(PreservedMaterialState, fileURL: URL, fileRevision: BoundedFileReader.FileRevisionSnapshot?)
        case unreadable(Error, fileURL: URL)
    }

    private enum PendingCloseDisposition {
        case none
        case alreadyPreserved
        case discardUnsavedOnly
        case discard
        case discardManagedByCoordinator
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
    /// Test override for bounded operation timeout protecting spill probes/saves, document loads, and resource validation (H22-41).
    static var busyOperationTimeoutForTesting: TimeInterval?
    private static var maxPreservedByteBudget: Int { maxPreservedByteBudgetForTesting ?? (24 * 1024 * 1024) }
    private static var maxSpillEntryBytes: Int { maxSpillEntryBytesForTesting ?? (48 * 1024 * 1024) }
    private static var maxSpillTotalBytes: Int { maxSpillTotalBytesForTesting ?? (64 * 1024 * 1024) }
    static var busyOperationTimeout: TimeInterval { max(0.02, busyOperationTimeoutForTesting ?? 10.0) }
    /// Serialized background worker owning spill I/O; tracked by identity so timeouts rotate
    /// ONLY the currently active queue and release abandoned worker slots as each queue drains (H15-16, H22-41, H24-16).
    private final class SpillWorkerQueue: @unchecked Sendable {
        let id = UUID()
        let queue: DispatchQueue
        var pendingTasks: Int = 0
        var isAbandoned: Bool = false

        init(label: String) {
            self.queue = DispatchQueue(label: label, qos: .userInitiated)
        }
    }

    private static let spillQueueLock = NSLock()
    private static var activeSpillWorker = SpillWorkerQueue(label: "com.xykong.Markdown.FeedbackMaterialSpillIO.0")
    private static var nextSpillWorkerSerial: UInt64 = 1
    private static var abandonedSpillWorkers: [UUID: SpillWorkerQueue] = [:]
    private static let maxAbandonedSpillWorkers = 4

    static var abandonedSpillWorkerCountForTesting: Int {
        spillQueueLock.lock(); defer { spillQueueLock.unlock() }
        return abandonedSpillWorkers.count
    }

    static var activeSpillWorkerIDForTesting: UUID {
        spillQueueLock.lock(); defer { spillQueueLock.unlock() }
        return activeSpillWorker.id
    }

    @discardableResult
    private static func enqueueSpillWork(_ work: @escaping (UUID) -> Void) -> UUID {
        spillQueueLock.lock()
        let worker = activeSpillWorker
        worker.pendingTasks += 1
        let workerID = worker.id
        spillQueueLock.unlock()
        worker.queue.async {
            defer {
                spillQueueLock.lock()
                worker.pendingTasks = max(0, worker.pendingTasks - 1)
                if worker.isAbandoned && worker.pendingTasks == 0 {
                    abandonedSpillWorkers.removeValue(forKey: worker.id)
                }
                spillQueueLock.unlock()
            }
            work(workerID)
        }
        return workerID
    }

    static func rotateSpillIOQueueAfterTimeout(forWorkerID workerID: UUID? = nil) {
        spillQueueLock.lock()
        defer { spillQueueLock.unlock() }
        if let workerID, activeSpillWorker.id != workerID {
            return
        }
        guard activeSpillWorker.pendingTasks > 0 else { return }
        guard abandonedSpillWorkers.count < maxAbandonedSpillWorkers else { return }
        activeSpillWorker.isAbandoned = true
        abandonedSpillWorkers[activeSpillWorker.id] = activeSpillWorker
        let serial = nextSpillWorkerSerial
        nextSpillWorkerSerial &+= 1
        activeSpillWorker = SpillWorkerQueue(label: "com.xykong.Markdown.FeedbackMaterialSpillIO.\(serial)")
    }

    /// Coordinated spill publication/adoption/retirement arbiter per incident across rotated queues:
    /// makes the decision to commit and retire predecessors irrevocable BEFORE unlinking any
    /// predecessor (`H24-01`), publishes the worker's `writtenFileRevision` alongside the URL so
    /// main-thread watchdogs/thaw never block on `lstat` (`H26-20`), and coordinates in-place
    /// replacements with parent discards (`H24-07`).
    private final class SpillCommitArbiter: @unchecked Sendable {
        enum Phase: Equatable {
            case active
            case committingInPlace(URL)
            case committed(url: URL, fileRevision: BoundedFileReader.FileRevisionSnapshot?)
            case cancelled
        }

        let id = UUID()
        let incidentID: UUID
        var workerID: UUID?
        var phase: Phase = .active
        var isWorkerRunning: Bool = true
        var timedOut: Bool = false
        var discardRequested: Bool = false
        private let finishCondition = NSCondition()

        init(incidentID: UUID) {
            self.incidentID = incidentID
        }

        func markWorkerFinished() {
            finishCondition.lock()
            isWorkerRunning = false
            finishCondition.broadcast()
            finishCondition.unlock()
        }

        func waitUntilWorkerFinished() {
            finishCondition.lock()
            while isWorkerRunning {
                finishCondition.wait()
            }
            finishCondition.unlock()
        }
    }

    private static let spillCommitLock = NSLock()
    private static var activeSpillCommitArbiterByIncident: [UUID: SpillCommitArbiter] = [:]
    private static var inFlightSpillArbitersByIncident: [UUID: [SpillCommitArbiter]] = [:]

    private static func beginSpillCommitArbiter(for id: UUID) -> SpillCommitArbiter {
        let arbiter = SpillCommitArbiter(incidentID: id)
        spillCommitLock.lock()
        if let previous = activeSpillCommitArbiterByIncident[id], previous.phase == .active {
            previous.phase = .cancelled
        }
        activeSpillCommitArbiterByIncident[id] = arbiter
        inFlightSpillArbitersByIncident[id, default: []].append(arbiter)
        spillCommitLock.unlock()
        return arbiter
    }

    private static func attachWorkerID(_ workerID: UUID, to arbiter: SpillCommitArbiter) {
        spillCommitLock.lock()
        arbiter.workerID = workerID
        spillCommitLock.unlock()
    }

    private static func finishSpillCommitArbiter(_ arbiter: SpillCommitArbiter) {
        spillCommitLock.lock()
        if activeSpillCommitArbiterByIncident[arbiter.incidentID] === arbiter {
            activeSpillCommitArbiterByIncident.removeValue(forKey: arbiter.incidentID)
        }
        if var list = inFlightSpillArbitersByIncident[arbiter.incidentID] {
            list.removeAll { $0 === arbiter }
            if list.isEmpty {
                inFlightSpillArbitersByIncident.removeValue(forKey: arbiter.incidentID)
            } else {
                inFlightSpillArbitersByIncident[arbiter.incidentID] = list
            }
        }
        spillCommitLock.unlock()
        arbiter.markWorkerFinished()
    }

    /// Cancels `arbiter` ONLY if it has not yet committed; returns the irrevocably committed URL
    /// and worker-captured file revision if publication already crossed the point of no return (`H24-01`, `H26-20`).
    @discardableResult
    private static func cancelOrMarkTimedOutSpillCommitArbiter(_ arbiter: SpillCommitArbiter) -> (url: URL, fileRevision: BoundedFileReader.FileRevisionSnapshot?)? {
        spillCommitLock.lock()
        defer { spillCommitLock.unlock() }
        if activeSpillCommitArbiterByIncident[arbiter.incidentID] === arbiter {
            activeSpillCommitArbiterByIncident.removeValue(forKey: arbiter.incidentID)
        }
        switch arbiter.phase {
        case .active:
            arbiter.phase = .cancelled
            arbiter.timedOut = true
            return nil
        case .committingInPlace:
            arbiter.timedOut = true
            return nil
        case .committed(let committedURL, let fileRev):
            arbiter.timedOut = true
            return (committedURL, fileRev)
        case .cancelled:
            arbiter.timedOut = true
            return nil
        }
    }

    private static func invalidateActiveSpillCommitArbiters(for id: UUID) {
        spillCommitLock.lock()
        if let active = activeSpillCommitArbiterByIncident.removeValue(forKey: id) {
            if active.phase == .active {
                active.phase = .cancelled
            }
            active.timedOut = true
        }
        spillCommitLock.unlock()
    }

    /// Claims a parent discard for `id`: cancels any `.active` arbiter immediately and returns
    /// every still-running arbiter (marked `discardRequested = true`) so discard waits for any
    /// in-place or irrevocable write before scanning and clearing `dir` (`H24-07`).
    private static func claimDiscardAndCollectInFlightArbiters(for id: UUID) -> [SpillCommitArbiter] {
        spillCommitLock.lock()
        defer { spillCommitLock.unlock() }
        activeSpillCommitArbiterByIncident.removeValue(forKey: id)
        let list = inFlightSpillArbitersByIncident[id] ?? []
        for arbiter in list {
            arbiter.discardRequested = true
            if arbiter.phase == .active {
                arbiter.phase = .cancelled
            }
        }
        return list
    }

    private static func isSpillCommitArbiterActive(_ arbiter: SpillCommitArbiter) -> Bool {
        spillCommitLock.lock()
        defer { spillCommitLock.unlock() }
        return arbiter.phase == .active
            && !arbiter.discardRequested
            && activeSpillCommitArbiterByIncident[arbiter.incidentID] === arbiter
    }

    private static func isSpillCommitArbiterCommitted(_ arbiter: SpillCommitArbiter) -> Bool {
        spillCommitLock.lock()
        defer { spillCommitLock.unlock() }
        if case .committed = arbiter.phase { return true }
        return false
    }

    private static func tryCommitExclusiveWrite(
        _ arbiter: SpillCommitArbiter,
        targetURL: URL,
        fileRevision: BoundedFileReader.FileRevisionSnapshot?
    ) -> Bool {
        spillCommitLock.lock()
        defer { spillCommitLock.unlock() }
        guard arbiter.phase == .active,
              !arbiter.discardRequested,
              activeSpillCommitArbiterByIncident[arbiter.incidentID] === arbiter else {
            if arbiter.phase == .active {
                arbiter.phase = .cancelled
            }
            return false
        }
        arbiter.phase = .committed(url: targetURL, fileRevision: fileRevision)
        return true
    }

    private static func tryBeginInPlaceCommit(_ arbiter: SpillCommitArbiter, targetURL: URL) -> Bool {
        spillCommitLock.lock()
        defer { spillCommitLock.unlock() }
        guard arbiter.phase == .active,
              !arbiter.discardRequested,
              activeSpillCommitArbiterByIncident[arbiter.incidentID] === arbiter else {
            if arbiter.phase == .active {
                arbiter.phase = .cancelled
            }
            return false
        }
        arbiter.phase = .committingInPlace(targetURL)
        return true
    }

    /// Aborts an in-place replacement that never wrote to disk so watchdogs and late callbacks
    /// never mistake a failed revision check or thrown replacement for a durable commit (H27-10).
    private static func abortInPlaceCommit(_ arbiter: SpillCommitArbiter) {
        spillCommitLock.lock()
        if case .committingInPlace = arbiter.phase {
            arbiter.phase = .cancelled
        }
        if activeSpillCommitArbiterByIncident[arbiter.incidentID] === arbiter {
            activeSpillCommitArbiterByIncident.removeValue(forKey: arbiter.incidentID)
        }
        spillCommitLock.unlock()
    }

    /// Finalizes an in-place replacement write: returns `true` if committed irrevocably (even if a
    /// watchdog fired while replacing the predecessor in place), or `false` if parent discard
    /// claimed the incident and the file must be discarded (`H24-07`, `H26-20`).
    private static func finishInPlaceCommitOrDiscard(
        _ arbiter: SpillCommitArbiter,
        targetURL: URL,
        fileRevision: BoundedFileReader.FileRevisionSnapshot?
    ) -> Bool {
        spillCommitLock.lock()
        defer { spillCommitLock.unlock() }
        if arbiter.discardRequested {
            arbiter.phase = .cancelled
            return false
        }
        arbiter.phase = .committed(url: targetURL, fileRevision: fileRevision)
        return true
    }

    /// R59 H-F14: Optional monotonic clock hook for deterministic spill-lock deadline testing independent of wall clock shifts.
    static var spillLockMonotonicClockForTesting: (() -> TimeInterval)? = nil
    /// R59 H-F12: Shared transaction JSON byte ceiling enforced before moving any file AND matched by recovery.
    internal static let maxDiscardTransactionBytes = 1024 * 1024
    private static let maxLegacyDiscardTransactionRecoveryBytes = 8 * 1024 * 1024

    /// Splits a candidate list of spill URLs into deterministic reversible transaction batches whose
    /// worst-case encoded JSON (including every `rollbackFilename` and `committed: true`) strictly
    /// fits within `maxBytes` BEFORE moving any file on disk (R59 H-F12).
    internal static func partitionDiscardURLsIntoTransactionBatches(
        _ urls: [URL],
        incidentID: UUID,
        maxBytes: Int = maxDiscardTransactionBytes
    ) -> [[URL]]? {
        guard !urls.isEmpty else { return [] }
        let sampleStage = "\(discardStagePrefix)\(UUID().uuidString).tmp"
        let sampleRollback = "\(discardRollbackPrefix)\(UUID().uuidString).bak"
        let sampleTxID = UUID().uuidString
        func worstCaseSize(for batch: [URL]) -> Int? {
            let tx = DiscardStagingTransaction(
                version: 1,
                transactionID: sampleTxID,
                incidentID: incidentID.uuidString,
                ownerPID: Int32.max,
                committed: true,
                entries: batch.map {
                    DiscardStagingTransaction.Entry(
                        originalFilename: $0.lastPathComponent,
                        stagedFilename: sampleStage,
                        rollbackFilename: sampleRollback
                    )
                }
            )
            return (try? JSONEncoder().encode(tx))?.count
        }
        // Fast path: check full list in one shot first.
        if let fullSize = worstCaseSize(for: urls), fullSize <= maxBytes {
            return [urls]
        }
        // Estimate base envelope overhead + per-entry encoded byte cost and validate every batch with exact encoding.
        let envelopeTx = DiscardStagingTransaction(
            version: 1,
            transactionID: sampleTxID,
            incidentID: incidentID.uuidString,
            ownerPID: Int32.max,
            committed: true,
            entries: []
        )
        guard let envelopeBytes = (try? JSONEncoder().encode(envelopeTx))?.count, envelopeBytes < maxBytes else {
            return nil
        }
        var batches: [[URL]] = []
        var current: [URL] = []
        var estimatedBytes = envelopeBytes
        for url in urls {
            let entry = DiscardStagingTransaction.Entry(
                originalFilename: url.lastPathComponent,
                stagedFilename: sampleStage,
                rollbackFilename: sampleRollback
            )
            guard let entrySize = (try? JSONEncoder().encode(entry))?.count else { return nil }
            let entryCost = entrySize + 2 // JSON array comma + safety margin
            if envelopeBytes + entryCost > maxBytes {
                return nil
            }
            if !current.isEmpty && (estimatedBytes + entryCost > maxBytes) {
                // Verify exact serialized batch size before closing batch.
                if let exact = worstCaseSize(for: current), exact <= maxBytes {
                    batches.append(current)
                    current = [url]
                    estimatedBytes = envelopeBytes + entryCost
                } else {
                    return nil
                }
            } else {
                current.append(url)
                estimatedBytes += entryCost
            }
        }
        if !current.isEmpty {
            guard let exact = worstCaseSize(for: current), exact <= maxBytes else { return nil }
            batches.append(current)
        }
        return batches
    }

    /// Acquires a bounded interprocess advisory lock (`O_EXLOCK | O_NONBLOCK`) in `dir` when using
    /// default filesystem I/O so concurrent host processes serialize inventory and spill publication.
    /// Fails closed on any non-contention open error or lock timeout instead of running unlocked (`H24-03`, `H25-07`).
    /// R59 H-F14: Uses a monotonic clock and enforces the deadline on every retry including `EINTR`.
    private static func withInterprocessSpillLock<T>(in dir: URL, enabled: Bool, _ body: () throws -> T) throws -> T {
        guard enabled else { return try body() }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = dir.appendingPathComponent(".spill.lock")
        let clock: () -> TimeInterval = spillLockMonotonicClockForTesting ?? { ProcessInfo.processInfo.systemUptime }
        let deadline = clock() + max(0.05, spillLockTimeoutForTesting ?? 5.0)
        var fd: Int32 = -1
        while true {
            fd = lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { errno = EINVAL; return -1 }
                return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, 0o600)
            }
            if fd >= 0 { break }
            let openErr = errno
            if openErr == EINTR {
                if clock() >= deadline {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                }
                continue
            }
            if openErr == EWOULDBLOCK || openErr == EAGAIN {
                if clock() >= deadline {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                }
                usleep(10_000)
                continue
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(openErr))
        }
        defer {
            Darwin.close(fd)
        }
        return try body()
    }
    private static var retained: [UUID: FeedbackMaterialWindow] = [:]
    private static var preservedStates: [UUID: PreservedMaterialState] = [:]
    private static var preservedOrder: [UUID] = []
    /// Holds entries temporarily evicted from RAM while their durable disk spill write is in flight
    /// so reopening an evicted incident mid-spill never loses data and failed spills restore to RAM (H17-06).
    private static var spillingEvictedStates: [UUID: PreservedMaterialState] = [:]
    private struct PersistedSpillSummary {
        var hasAlternates: Bool
        var hasSelectedResources: Bool
        var isKnown: Bool
    }

    private static var spillProtectionByIncident: [UUID: SpillProtectionRecord] = [:]
    private static var activeEditorAdoptedSlotVersions: [UUID: [String: UUID]] = [:]
    /// Tracks incidents with known user-edited disk spills so `GeneralFeedbackDraftStore` preserves
    /// and discards them cleanly without blocking main-thread disk scans (H16-04, H16-18).
    private static var incidentsWithSpillFiles: Set<UUID> = []
    /// Tracks persisted alternate/resource presence per disk-spilled incident so closed 24-48 MiB
    /// drafts still trigger alternate-deletion confirmation and resource export warnings (H21-05).
    private static var spillSummaryByIncident: [UUID: PersistedSpillSummary] = [:]

    private static func spillSummary(for state: PreservedMaterialState) -> PersistedSpillSummary {
        let hasAlts = !state.allAlternates.isEmpty
        let hasRes = !(state.documentSlot?.resources.isEmpty ?? true)
            || !(state.previousDocumentSlot?.resources.isEmpty ?? true)
            || state.allAlternates.contains(where: {
                !($0.documentSlot?.resources.isEmpty ?? true)
                    || !($0.previousDocumentSlot?.resources.isEmpty ?? true)
            })
        return PersistedSpillSummary(hasAlternates: hasAlts, hasSelectedResources: hasRes, isKnown: true)
    }

    private static func recordSpillSummary(_ incoming: PersistedSpillSummary, for id: UUID, mergeWithExisting: Bool) {
        if mergeWithExisting, let existing = spillSummaryByIncident[id] {
            spillSummaryByIncident[id] = PersistedSpillSummary(
                hasAlternates: existing.hasAlternates || incoming.hasAlternates,
                hasSelectedResources: existing.hasSelectedResources || incoming.hasSelectedResources,
                isKnown: existing.isKnown && incoming.isKnown
            )
        } else {
            spillSummaryByIncident[id] = incoming
        }
    }
    /// Tracks active asynchronous spill saves by monotonic batch ID for coordinated app termination
    /// waiting without losing a failure callback queued before waiter registration (H16-16, H17-04).
    private static var currentSpillSaveBatchID: UInt64 = 0
    private static var activeSpillSaveBatchID: UInt64? = nil
    private struct UnresolvedSpillFailureMarker: Equatable {
        let batchID: UInt64
        let token: UUID?
    }

    /// Tracks unresolved failed/dirty spill saves per incident UUID together with the originating
    /// attempt token so a late unwound discard can retire ONLY its own marker while preserving
    /// independent newer failures (H18-07, H26-17).
    private static var unresolvedFailedSpillByIncident: [UUID: UnresolvedSpillFailureMarker] = [:]
    /// Tracks failed disk cleanup jobs for already-evicted/discarded incidents separately from
    /// unsaved edit spill failures so dismissing a cleanup-only banner does not strand quit warnings
    /// while unrelated dirty spills still block a clean quit (H22-43, H26-17).
    private static var unresolvedCleanupFailuresByIncident: [UUID: UnresolvedSpillFailureMarker] = [:]
    /// Tracks failed unclaimed-file discards separately from unsaved local content so a
    /// pre-mutation obsolete-inventory refusal settles on a confirming rescan while true
    /// rollback/I/O failures and dirty drafts still block quit (R41 F-11).
    private static var unresolvedUnclaimedDiscardByIncident: [UUID: (marker: UnresolvedSpillFailureMarker, preMutationInventoryMismatch: Bool)] = [:]
    /// Tracks the exact `stateVersion` durably committed to disk for closed materials per incident
    /// separately from `incidentsWithSpillFiles` (which may reflect uncertain inventory after a
    /// timed-out initial probe, R41 F-01).
    private static var durableClosedStateVersionByIncident: [UUID: UUID] = [:]

    /// Test hooks for deterministic fault injection on discard transaction commit writes and
    /// rollback file writes/removals (H29-06, H29-09).
    static var discardTransactionWriterForTesting: ((Data, URL, Bool) throws -> Void)? = nil
    static var afterFirstDiscardRollbackWriteForTesting: ((URL) throws -> Void)? = nil
    static var discardRollbackRemoverForTesting: ((URL) throws -> Void)? = nil

    private static func writeDiscardTransaction(_ data: Data, to txURL: URL, committed: Bool) throws {
        if let writer = discardTransactionWriterForTesting {
            try writer(data, txURL, committed)
        } else {
            try PrivateFileWriter.writeAtomic(data, to: txURL)
        }
    }

    private static func removeDiscardRollbackFile(at url: URL) throws {
        if let remover = discardRollbackRemoverForTesting {
            try remover(url)
        } else {
            try FileManager.default.removeItem(at: url)
        }
    }
    /// `.flux-discard-stage-*.tmp` so interrupted discards recover uncommitted drafts or finish
    /// committed unlinks on restart and never leave unaccounted private bytes (H26-19).
    private struct DiscardStagingTransaction: Codable {
        struct Entry: Codable, Equatable {
            let originalFilename: String
            let stagedFilename: String
            var rollbackFilename: String? = nil
        }
        let version: Int
        let transactionID: String
        let incidentID: String
        let ownerPID: Int32
        var committed: Bool
        var entries: [Entry]
    }
    private static let discardTransactionPrefix = ".flux-discard-tx-"
    private static let discardStagePrefix = ".flux-discard-stage-"
    private static let discardRollbackPrefix = ".flux-discard-rollback-"
    private static let discardTxLock = NSLock()
    private static var activeDiscardTransactionIDs: Set<String> = []
    /// Test seams for inspecting or interrupting real discard staging before/after commit (`H26-19`).
    static var beforeDiscardCommitPointHookForTesting: ((UUID) -> Void)?
    static var afterDiscardCommitPointHookForTesting: ((UUID) -> Void)?
    /// Test seams for deterministic detached ZIP retry destination & completion verification (`H26-02`).
    static var detachedZIPRetryDestinationProviderForTesting: (() -> URL?)?
    static var detachedZIPRetryCompletionForTesting: ((Result<URL, Error>) -> Void)?
    /// Tracks failed predecessor-retirement removals per incident so the committed replacement stays
    /// readable, obsolete sibling bytes stay counted in quota until actually removed, and targeted
    /// cleanup retry never repeats publication (`H24-12`).
    private static var pendingSiblingCleanupDebtByIncident: [UUID: [PendingSiblingCleanupItem]] = [:]
    /// Captures live/RAM snapshots before parent `discardArchivedMaterials` runs so unwinding a
    /// stalled discard on timeout or cancelled quit keeps rescue actions populated (`H24-15`).
    private struct ActiveDiscardRecoveryContext {
        let attemptID: UUID
        let handle: DiscardAttemptHandle
        let cleanupToken: UUID
        let baselineState: PreservedMaterialState?
        let previousProtection: SpillProtectionRecord?
        let previousHadSpillFiles: Bool
        let previousSpillSummary: PersistedSpillSummary?
        let baselineMaterialEditRevision: UInt64
        var unwound: Bool
    }
    private static var activeDiscardRecoveryByIncident: [UUID: ActiveDiscardRecoveryContext] = [:]
    private struct ClosedVerifiedSpillBacking {
        struct SnapshotMetadata {
            let id: UUID?
            let notes: String
            let notesEditRevision: UInt64
            let includeDiagnostics: Bool
            let diagnosticsEditRevision: UInt64
            let explicitDiagnosticsChoice: Bool
            let userEditedDiagnostics: Bool
            let customDiagnostics: String?
            let diagnosticsContentRevision: UInt64
        }

        let filename: String
        let stateVersion: UUID?
        let fileRevision: BoundedFileReader.FileRevisionSnapshot?
        let liveParentOwnerSnapshotID: UUID?
        let maxDiagnosticsEditRevision: UInt64
        let activeSnapshot: SnapshotMetadata
        let alternateSnapshots: [SnapshotMetadata]

        static func from(
            filename: String,
            fileRevision: BoundedFileReader.FileRevisionSnapshot?,
            state: PreservedMaterialState
        ) -> ClosedVerifiedSpillBacking {
            let active = SnapshotMetadata(
                id: state.activeSnapshotID,
                notes: state.notes,
                notesEditRevision: state.textEditRevision,
                includeDiagnostics: state.includeDiagnostics,
                diagnosticsEditRevision: state.diagnosticsEditRevision,
                explicitDiagnosticsChoice: state.explicitDiagnosticsChoice,
                userEditedDiagnostics: state.userEditedDiagnostics,
                customDiagnostics: state.customDiagnostics,
                diagnosticsContentRevision: state.diagnosticsContentRevision
            )
            let alts = state.allAlternates.map { alt in
                SnapshotMetadata(
                    id: alt.id,
                    notes: alt.notes,
                    notesEditRevision: alt.textEditRevision,
                    includeDiagnostics: alt.includeDiagnostics,
                    diagnosticsEditRevision: alt.diagnosticsEditRevision,
                    explicitDiagnosticsChoice: alt.explicitDiagnosticsChoice,
                    userEditedDiagnostics: alt.userEditedDiagnostics,
                    customDiagnostics: alt.customDiagnostics,
                    diagnosticsContentRevision: alt.diagnosticsContentRevision
                )
            }
            let maxDiagRev = max(active.diagnosticsEditRevision, alts.map(\.diagnosticsEditRevision).max() ?? 0)
            return ClosedVerifiedSpillBacking(
                filename: filename,
                stateVersion: state.stateVersion,
                fileRevision: fileRevision,
                liveParentOwnerSnapshotID: state.liveParentOwnerSnapshotID,
                maxDiagnosticsEditRevision: maxDiagRev,
                activeSnapshot: active,
                alternateSnapshots: alts
            )
        }

        func matchesParentMetadata(
            notes: String,
            notesEditRevision: UInt64,
            includeDiagnostics: Bool,
            diagnosticsEditRevision: UInt64,
            diagnosticsContentRevision: UInt64,
            explicitDiagnosticsChoice: Bool,
            userEditedDiagnostics: Bool,
            customDiagnostics: String?
        ) -> Bool {
            func snapMatches(_ snap: SnapshotMetadata) -> Bool {
                let sameNotes = snap.notes.utf8.elementsEqual(notes.utf8)
                let sameCustomDiag = FeedbackMaterialWindow.utf8EqualOptional(snap.customDiagnostics, customDiagnostics)
                return sameNotes
                    && snap.includeDiagnostics == includeDiagnostics
                    && snap.userEditedDiagnostics == userEditedDiagnostics
                    && sameCustomDiag
                    && notesEditRevision <= snap.notesEditRevision
                    && diagnosticsEditRevision <= maxDiagnosticsEditRevision
                    && diagnosticsEditRevision <= snap.diagnosticsEditRevision
                    && diagnosticsContentRevision <= snap.diagnosticsContentRevision
                    && (!explicitDiagnosticsChoice || snap.explicitDiagnosticsChoice)
            }
            // F-03: Compare against the parent-owned snapshot (which may be a retained alternate
            // after Switch Saved Draft) rather than only the top-level active snapshot!
            if let ownerID = liveParentOwnerSnapshotID {
                if activeSnapshot.id == ownerID {
                    return snapMatches(activeSnapshot)
                }
                if let ownedAlt = alternateSnapshots.first(where: { $0.id == ownerID }) {
                    return snapMatches(ownedAlt)
                }
            }
            if alternateSnapshots.isEmpty {
                return snapMatches(activeSnapshot)
            }
            if explicitDiagnosticsChoice && diagnosticsEditRevision > maxDiagnosticsEditRevision {
                return false
            }
            if snapMatches(activeSnapshot) { return true }
            return alternateSnapshots.contains(where: snapMatches)
        }
    }

    private struct TerminationSpillFingerprint: Equatable {
        let liveParentOwnerSnapshotID: UUID?
        let notesUTF8: [UInt8]
        let textEditRevision: UInt64
        let includeDiagnostics: Bool
        let diagnosticsEditRevision: UInt64
        let explicitDiagnosticsChoice: Bool
        let userEditedDiagnostics: Bool
        let customDiagnosticsUTF8: [UInt8]?
        let diagnosticsContentRevision: UInt64
        let activeModeIndex: Int
        let sampleTextUTF8: [UInt8]
        let sampleResources: [String]
        let docTextUTF8: [UInt8]?
        let docResources: [String]
        let prevDocTextUTF8: [UInt8]?
        let prevDocResources: [String]
        let alternateSummaries: [String]

        init(_ state: PreservedMaterialState) {
            self.liveParentOwnerSnapshotID = state.liveParentOwnerSnapshotID
            self.notesUTF8 = Array(state.notes.utf8)
            self.textEditRevision = state.textEditRevision
            self.includeDiagnostics = state.includeDiagnostics
            self.diagnosticsEditRevision = state.diagnosticsEditRevision
            self.explicitDiagnosticsChoice = state.explicitDiagnosticsChoice
            self.userEditedDiagnostics = state.userEditedDiagnostics
            self.customDiagnosticsUTF8 = state.customDiagnostics.map { Array($0.utf8) }
            self.diagnosticsContentRevision = state.diagnosticsContentRevision
            self.activeModeIndex = state.activeModeIndex
            self.sampleTextUTF8 = Array(state.sampleSlot.text.utf8)
            self.sampleResources = state.sampleSlot.resources.map(\.path)
            self.docTextUTF8 = state.documentSlot.map { Array($0.text.utf8) }
            self.docResources = state.documentSlot?.resources.map(\.path) ?? []
            self.prevDocTextUTF8 = state.previousDocumentSlot.map { Array($0.text.utf8) }
            self.prevDocResources = state.previousDocumentSlot?.resources.map(\.path) ?? []
            self.alternateSummaries = state.allAlternates.map { alt in
                let diag = alt.customDiagnostics ?? ""
                let doc = alt.documentSlot?.text ?? ""
                return "\(alt.id.uuidString)|\(alt.activeModeIndex)|\(alt.includeDiagnostics)|\(alt.diagnosticsEditRevision)|\(alt.diagnosticsContentRevision)|\(alt.textEditRevision)|\(alt.userEditedDiagnostics)|\(alt.notes.utf8.count):\(alt.notes)|\(diag.utf8.count):\(diag)|\(alt.sampleSlot.text.utf8.count):\(alt.sampleSlot.text)|\(doc.utf8.count):\(doc)"
            }
        }
    }

    private struct ActiveStandaloneTerminationSpill {
        let token: UUID
        let fingerprint: TerminationSpillFingerprint
        let state: PreservedMaterialState
        let arbiter: SpillCommitArbiter
        let workerID: UUID
    }

    private struct PendingFollowUpTerminationSpill {
        let token: UUID
        let fingerprint: TerminationSpillFingerprint
        let state: PreservedMaterialState
        let mergeBacking: ClosedVerifiedSpillBacking?
    }

    /// Tracks verified on-disk spill backings for cleanly closed materials windows so subsequent
    /// quits skip redundant empty-sample writes when parent metadata is unchanged, and merge into
    /// + atomically replace only the verified backing when parent metadata changed (H35-05).
    private static var closedVerifiedBackingByIncident: [UUID: ClosedVerifiedSpillBacking] = [:]
    /// Tracks active and queued standalone termination spill writes keyed by full state fingerprint
    /// so editing after a cancelled quit always schedules and waits for the newer snapshot (H35-03).
    private static var activeStandaloneTerminationSpillByIncident: [UUID: ActiveStandaloneTerminationSpill] = [:]
    private static var pendingFollowUpTerminationSpillByIncident: [UUID: PendingFollowUpTerminationSpill] = [:]
    /// Process-bounded worker pool for document picking and resource validation so slow/stalled
    /// reads never spawn unbounded concurrent global-queue jobs across retries (H35-12).
    private final class MaterialReadCancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }
        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }
    private static let materialReadSlotLock = NSLock()
    private static var activeMaterialReadSlots = 0
    private static var maxObservedMaterialReadSlotsForTesting = 0
    static var maxConcurrentMaterialReadSlotsForTesting: Int?
    private static var maxConcurrentMaterialReadSlots: Int {
        max(1, maxConcurrentMaterialReadSlotsForTesting ?? 2)
    }
    static var activeMaterialReadSlotsForTesting: Int {
        materialReadSlotLock.lock(); defer { materialReadSlotLock.unlock() }
        return activeMaterialReadSlots
    }
    static var maxObservedMaterialReadSlotsSnapshotForTesting: Int {
        materialReadSlotLock.lock(); defer { materialReadSlotLock.unlock() }
        return maxObservedMaterialReadSlotsForTesting
    }
    private struct QueuedMaterialReadSlotWaiter {
        let id: UUID
        let onGranted: () -> Void
    }
    private enum MaterialReadSlotTicket {
        case acquired
        case queued(UUID)
    }
    private static var coalescedMaterialSlotWaiters: [QueuedMaterialReadSlotWaiter] = []
    static var queuedMaterialReadSlotWaiterCountForTesting: Int {
        materialReadSlotLock.lock(); defer { materialReadSlotLock.unlock() }
        return coalescedMaterialSlotWaiters.count
    }

    /// Atomically acquires a bounded material read slot or registers a cancellable FIFO waiter
    /// under one lock so slot releases between failed acquisition and enqueue can never be missed (H-05).
    private static func acquireOrQueueMaterialReadSlot(onGranted: @escaping () -> Void) -> MaterialReadSlotTicket {
        materialReadSlotLock.lock()
        if activeMaterialReadSlots < maxConcurrentMaterialReadSlots {
            activeMaterialReadSlots += 1
            if activeMaterialReadSlots > maxObservedMaterialReadSlotsForTesting {
                maxObservedMaterialReadSlotsForTesting = activeMaterialReadSlots
            }
            materialReadSlotLock.unlock()
            return .acquired
        }
        let waiterID = UUID()
        coalescedMaterialSlotWaiters.append(QueuedMaterialReadSlotWaiter(id: waiterID, onGranted: onGranted))
        materialReadSlotLock.unlock()
        return .queued(waiterID)
    }

    /// Removes a cancelled/timed-out/superseded waiter from the global FIFO immediately so
    /// obsolete waiters cannot accumulate or waste a freed slot (H-05).
    private static func cancelQueuedMaterialReadSlotWaiter(_ id: UUID) {
        materialReadSlotLock.lock()
        coalescedMaterialSlotWaiters.removeAll { $0.id == id }
        materialReadSlotLock.unlock()
    }

    /// Releases a material read slot, directly transferring the reserved slot to the next live
    /// FIFO waiter when one exists (never decrementing and reopening a race); decrements ONLY
    /// when no waiter remains (H-05). Any waiter that finds itself cancelled/closed on main MUST
    /// call `releaseMaterialReadSlot()` to pass the reserved slot onward.
    private static func releaseMaterialReadSlot() {
        materialReadSlotLock.lock()
        if !coalescedMaterialSlotWaiters.isEmpty {
            let nextWaiter = coalescedMaterialSlotWaiters.removeFirst()
            materialReadSlotLock.unlock()
            DispatchQueue.main.async(execute: nextWaiter.onGranted)
            return
        }
        activeMaterialReadSlots = max(0, activeMaterialReadSlots - 1)
        materialReadSlotLock.unlock()
    }

    private static var spillBatchOutcomes: [UInt64: Bool] = [:]
    private static var activeSpillSaveTokens: [UUID: (batchID: UInt64, incidentID: UUID, isCleanupOnly: Bool, isProbeWait: Bool, isUnclaimedDiscard: Bool)] = [:]
    private static var activeSpillSaveHadFailureOrDirtyEdit = false
    private static var spillSaveTerminationWaiters: [(id: UUID, batchID: UInt64?, timer: DispatchSourceTimer, completion: (Bool) -> Void)] = []
    /// Optional test overrides for spill I/O, close-confirmation alert, and plain-text save (H12-13, H13-01, H13-11..H13-13, H15-14, H15-16, H17-18, H17-34, H17-48, H18-05, H25-02..H25-07).
    static var spillDirectoryForTesting: URL?
    static var spillFileReaderForTesting: ((URL) throws -> Data)?
    static var spillFileWriterForTesting: ((Data, URL) throws -> Void)?
    static var spillFileRemoverForTesting: ((URL) throws -> Void)?
    static var spillDirectoryEnumeratorForTesting: ((URL) throws -> [(url: URL, mtime: Date, size: Int)])?
    static var beforeDiscardEnumerationHookForTesting: ((UUID) -> Void)?
    /// Production-branch test hooks for real reversible staging (`H25-05`, `H25-06`) that do NOT switch off `useRealReversibleStaging`.
    static var productionDiscardLstatForTesting: ((URL) -> Int32)?
    static var productionDiscardUnlinkForTesting: ((URL) throws -> Void)?
    /// Injectable rename hook for production discard staging/rollback/reconciliation tests (`H27-03`, `H27-09`).
    /// Signature: `(src, dst, isExclusive) -> errno` (`0` = success, otherwise POSIX errno).
    static var productionDiscardRenameForTesting: ((URL, URL, Bool) -> Int32)?
    static var beforeKeepBothMainDeliveryHookForTesting: (() -> Void)?
    static var spillLockTimeoutForTesting: TimeInterval?
    static var resourceBudgetProbeForTesting: (() -> Bool)?
    static var confirmOversizedCloseAlertForTesting: ((FeedbackMaterialWindow) -> OversizedCloseChoice)?
    /// Test hook for external backing-file deletion or divergence reconciliation on close (`H24-11`).
    static var confirmBackingFileDivergenceForTesting: ((FeedbackMaterialWindow, BackingFileDivergence) -> BackingDivergenceChoice)?
    /// Test hook inspecting the real built oversized-close `NSAlert` and its bound `IncidentDraft` without presenting modal UI (H17-34).
    static var oversizedCloseAlertPresenterForTesting: ((NSAlert, IncidentDraft) -> NSApplication.ModalResponse)?
    static var confirmSpillRestoreConflictForTesting: ((FeedbackMaterialWindow) -> SpillRestoreConflictChoice)?
    /// Test hook selecting which saved version to restore when >= 2 distinct spill files exist (H18-05).
    static var chooseSpillRestoreVersionForTesting: ((FeedbackMaterialWindow, [SpillRestoreVersionChoice]) -> Int?)?
    /// Test hook inspecting the real ZIP package review alert summary text (H18-22).
    static var reviewPackageAlertPresenterForTesting: ((NSAlert) -> NSApplication.ModalResponse)?
    static var choosePlainTextSlotForTesting: (([(label: String, defaultFilename: String, text: String)]) -> Int?)?
    /// Test hook inspecting the real scrollable plain-text chooser `NSAlert` + `NSPopUpButton` (H17-18).
    static var presentPlainTextChooserAlertForTesting: ((NSAlert, NSPopUpButton) -> NSApplication.ModalResponse)?
    /// Test hook observing emitted accessibility notifications alongside `NSAccessibility.post` (H17-48).
    static var accessibilityNotificationObserverForTesting: ((Any, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]?) -> Void)?
    static var lastOversizedCloseOfferedPlainTextForTesting = false
    static var lastOversizedCloseOfferedZIPForTesting = false
    static var lastOversizedCloseOfferedSaveReportForTesting = false
    static var lastOversizedCloseDiagnosedSizeLimitForTesting = false
    static var lastOversizedCloseIncidentForTesting: ErrorIncident?
    enum OversizedCloseChoice { case keepOpen, saveZIP, savePlainText, saveReport, reportProblem, discardAndClose }
    enum SpillRestoreConflictChoice { case keepBoth, useRestored, keepCurrent }

    /// True when ANY materials window has an active asynchronous spill save in flight, an open
    /// window awaiting an initial/retry spill probe, or an unresolved failed/dirty spill or
    /// unacknowledged cleanup failure for ANY incident pending recovery (H16-16, H17-04, H18-07, H21-04, H22-43).
    static var hasPendingSpillSaves: Bool {
        !activeSpillSaveTokens.isEmpty
            || retained.values.contains(where: { $0.isSpillSaveInFlight || !$0.hasCompletedInitialSpillProbe || $0.isSpillRestoreInFlight })
            || !unresolvedFailedSpillByIncident.isEmpty
            || !unresolvedCleanupFailuresByIncident.isEmpty
            || !unresolvedUnclaimedDiscardByIncident.isEmpty
    }

    static var hasOpenWindowsWithPendingSpillProbe: Bool {
        retained.values.contains(where: { !$0.isClosed && (!$0.hasCompletedInitialSpillProbe || $0.isSpillRestoreInFlight) })
    }

    static var hasUnresolvedSpillFailures: Bool {
        !unresolvedFailedSpillByIncident.isEmpty
            || !unresolvedCleanupFailuresByIncident.isEmpty
            || !unresolvedUnclaimedDiscardByIncident.isEmpty
    }

    /// Returns the active unclaimed-discard failure token for `incidentID` when a pre-mutation
    /// inventory mismatch occurred so a confirming rescan settles ONLY that attempt (R41 F-11).
    static func currentUnclaimedDiscardFailureToken(for incidentID: UUID) -> UUID? {
        unresolvedUnclaimedDiscardByIncident[incidentID]?.marker.token
    }

    /// Settles a pre-mutation obsolete-discard refusal for `incidentID` after a confirming rescan
    /// succeeds, scoped strictly to `expectedToken`; never clears a true rollback/I/O failure or
    /// any unsaved local draft failure (R41 F-11).
    static func settlePreMutationUnclaimedDiscardMismatch(for incidentID: UUID, expectedToken: UUID?) {
        guard let entry = unresolvedUnclaimedDiscardByIncident[incidentID],
              entry.preMutationInventoryMismatch else {
            return
        }
        if let expectedToken, entry.marker.token != expectedToken {
            return
        }
        unresolvedUnclaimedDiscardByIncident.removeValue(forKey: incidentID)
    }

    /// Returns the active cleanup-failure token for `incidentID` so UI recovery rows bind
    /// dismissal/restoration strictly to the originating failure without clearing newer tokens (H29-10).
    static func currentCleanupFailureToken(for incidentID: UUID) -> UUID? {
        unresolvedCleanupFailuresByIncident[incidentID]?.token
    }

    /// Acknowledges dismissal or cancellation of a cleanup-only failure for an already-evicted draft
    /// without claiming disk removal succeeded and without touching any unrelated dirty spill failures
    /// or newer cleanup tokens (H22-43, H29-10).
    static func acknowledgeCleanupFailureDismissed(for incidentID: UUID, matchingToken: UUID? = nil) {
        if let matchingToken {
            if unresolvedCleanupFailuresByIncident[incidentID]?.token == matchingToken {
                unresolvedCleanupFailuresByIncident.removeValue(forKey: incidentID)
            }
        } else {
            unresolvedCleanupFailuresByIncident.removeValue(forKey: incidentID)
        }
    }

    static func pendingSiblingCleanupFilenames(for incidentID: UUID) -> Set<String> {
        Set((pendingSiblingCleanupDebtByIncident[incidentID] ?? []).map(\.filename))
    }

    static func pendingSiblingCleanupItems(for incidentID: UUID) -> [PendingSiblingCleanupItem] {
        pendingSiblingCleanupDebtByIncident[incidentID] ?? []
    }

    private static func recordPendingSiblingCleanupItems(_ items: [PendingSiblingCleanupItem], for incidentID: UUID) {
        guard !items.isEmpty else { return }
        var existing = pendingSiblingCleanupDebtByIncident[incidentID] ?? []
        for item in items {
            if !existing.contains(where: { $0.filename == item.filename }) {
                existing.append(item)
            }
        }
        pendingSiblingCleanupDebtByIncident[incidentID] = existing
        if let open = retained[incidentID], !open.isClosed {
            open.presentPendingSiblingCleanupRecoveryIfNeeded()
        }
    }

    /// Verifies that a candidate file to retire still matches the exact adopted `stateVersion`
    /// and/or `fileRevision` before deletion or in-place replacement (`H25-03`).
    private static func verifyRetirableSpillFile(
        at url: URL,
        expected: RetirableSpillIdentity,
        maxTotalBytes: Int,
        reader: ((URL) throws -> Data)?
    ) -> RetirableVerification {
        guard expected.stateVersion != nil || expected.fileRevision != nil else {
            return .divergedOrUnreadable
        }
        if reader == nil {
            var st = stat()
            let rc = url.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { errno = EINVAL; return -1 }
                return Darwin.lstat(p, &st)
            }
            if rc != 0 {
                return errno == ENOENT ? .absent : .divergedOrUnreadable
            }
            if let expectedRev = expected.fileRevision {
                let liveRev = BoundedFileReader.FileRevisionSnapshot(st)
                if liveRev != expectedRev {
                    return .divergedOrUnreadable
                }
            }
        }
        do {
            let data: Data
            if let reader {
                data = try reader(url)
                guard data.count <= maxTotalBytes else { return .divergedOrUnreadable }
            } else {
                data = try BoundedFileReader.read(url, maxBytes: maxTotalBytes, rejectSymlink: true)
            }
            let decoded = try JSONDecoder().decode(PreservedMaterialState.self, from: data)
            if let expectedVer = expected.stateVersion {
                return decoded.stateVersion == expectedVer ? .matches : .divergedOrUnreadable
            }
            return expected.fileRevision != nil ? .matches : .divergedOrUnreadable
        } catch {
            if isNoSuchFileError(error) {
                return .absent
            }
            return .divergedOrUnreadable
        }
    }

    /// Retries ONLY removing obsolete retired predecessor files recorded in
    /// `pendingSiblingCleanupDebtByIncident` without repeating spill publication (`H24-12`),
    /// verifying each candidate's expected version/revision under the spill lock first so a
    /// newer file created at the same path is preserved and protected (`H25-03`).
    static func retryPendingSiblingCleanup(for incidentID: UUID, completion: ((Bool) -> Void)? = nil) {
        guard let items = pendingSiblingCleanupDebtByIncident[incidentID], !items.isEmpty else {
            completion?(true)
            return
        }
        let dir = spillDirectory
        let maxTotal = maxSpillTotalBytes
        let reader = spillFileReaderForTesting
        let remover = spillFileRemoverForTesting
        let useInterprocessLock = (reader == nil && remover == nil)
        let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
        enqueueSpillWork { _ in
            var remaining: [PendingSiblingCleanupItem] = []
            var divergedProtected: [String] = []
            var survivorMissing = false
            let cleanupWork: () -> Void = {
                for item in items {
                    // H27-02: Whenever this cleanup item recorded a surviving copy, re-verify
                    // that survivor under the same spill lock BEFORE unlinking `item.url` so
                    // Retry Cleanup can never delete the sole remaining recoverable copy!
                    if let survivorURL = item.survivorURL,
                       item.survivorExpectedStateVersion != nil || item.survivorExpectedFileRevision != nil {
                        let survivorExpected = RetirableSpillIdentity(
                            stateVersion: item.survivorExpectedStateVersion,
                            fileRevision: item.survivorExpectedFileRevision
                        )
                        let survivorStatus = Self.verifyRetirableSpillFile(
                            at: survivorURL,
                            expected: survivorExpected,
                            maxTotalBytes: maxTotal,
                            reader: reader
                        )
                        if survivorStatus != .matches {
                            survivorMissing = true
                            switch Self.loadSpillStateOnWorker(at: item.url, maxTotalBytes: maxTotal, reader: reader) {
                            case .absent:
                                break
                            case .restored, .unreadable:
                                divergedProtected.append(item.filename)
                            }
                            continue
                        }
                    }
                    if item.expectedStateVersion != nil || item.expectedFileRevision != nil {
                        let expected = RetirableSpillIdentity(
                            stateVersion: item.expectedStateVersion,
                            fileRevision: item.expectedFileRevision
                        )
                        switch Self.verifyRetirableSpillFile(at: item.url, expected: expected, maxTotalBytes: maxTotal, reader: reader) {
                        case .absent:
                            continue
                        case .divergedOrUnreadable:
                            // Check if it is readable with a DIFFERENT version vs unreadable.
                            if case .restored = Self.loadSpillStateOnWorker(at: item.url, maxTotalBytes: maxTotal, reader: reader) {
                                // A newer valid version now resides at this path: protect it instead of deleting!
                                divergedProtected.append(item.filename)
                            } else {
                                remaining.append(item)
                            }
                            continue
                        case .matches:
                            break
                        }
                    }
                    do {
                        try effectiveRemover(item.url)
                    } catch {
                        if !isNoSuchFileError(error) {
                            remaining.append(PendingSiblingCleanupItem(
                                url: item.url,
                                filename: item.filename,
                                byteSize: item.byteSize,
                                errorDescription: error.localizedDescription,
                                expectedStateVersion: item.expectedStateVersion,
                                expectedFileRevision: item.expectedFileRevision,
                                survivorURL: item.survivorURL,
                                survivorExpectedStateVersion: item.survivorExpectedStateVersion,
                                survivorExpectedFileRevision: item.survivorExpectedFileRevision
                            ))
                        }
                    }
                }
            }
            do {
                try Self.withInterprocessSpillLock(in: dir, enabled: useInterprocessLock) {
                    cleanupWork()
                }
            } catch {
                remaining = items.map {
                    PendingSiblingCleanupItem(
                        url: $0.url,
                        filename: $0.filename,
                        byteSize: $0.byteSize,
                        errorDescription: error.localizedDescription,
                        expectedStateVersion: $0.expectedStateVersion,
                        expectedFileRevision: $0.expectedFileRevision,
                        survivorURL: $0.survivorURL,
                        survivorExpectedStateVersion: $0.survivorExpectedStateVersion,
                        survivorExpectedFileRevision: $0.survivorExpectedFileRevision
                    )
                }
            }
            DispatchQueue.main.async {
                if !divergedProtected.isEmpty {
                    var rec = spillProtectionByIncident[incidentID] ?? SpillProtectionRecord()
                    rec.protectedFilenames.formUnion(divergedProtected)
                    spillProtectionByIncident[incidentID] = rec
                    incidentsWithSpillFiles.insert(incidentID)
                }
                if remaining.isEmpty {
                    pendingSiblingCleanupDebtByIncident.removeValue(forKey: incidentID)
                    unresolvedCleanupFailuresByIncident.removeValue(forKey: incidentID)
                } else {
                    pendingSiblingCleanupDebtByIncident[incidentID] = remaining
                }
                if let open = retained[incidentID], !open.isClosed {
                    if !divergedProtected.isEmpty {
                        open.hasSpillConflict = true
                        open.presentConflictSpillRecovery(
                            diskCount: divergedProtected.count + (survivorMissing ? 0 : 1),
                            hasUnsavedLocalEdit: false
                        )
                    }
                    open.refreshAfterPendingSiblingCleanupAttempt(allRemoved: remaining.isEmpty && divergedProtected.isEmpty)
                }
                completion?(remaining.isEmpty && divergedProtected.isEmpty)
            }
        }
    }

    /// Unwinds a stalled parent `Discard Draft` operation on deadline expiry or cancelled quit:
    /// cancels the stalled attempt's worker handle (`H25-02`), rotates ONLY the affected worker queue,
    /// restores the captured materials baseline to RAM so rescue actions remain populated, and
    /// settles the stalled cleanup token (`H24-15`).
    static func unwindStalledDiscard(for incidentID: UUID, workerID: UUID?) {
        rotateSpillIOQueueAfterTimeout(forWorkerID: workerID)
        guard var ctx = activeDiscardRecoveryByIncident[incidentID], !ctx.unwound else { return }
        ctx.handle.cancel()
        ctx.unwound = true
        activeDiscardRecoveryByIncident[incidentID] = ctx
        if ctx.previousHadSpillFiles || ctx.previousProtection != nil {
            incidentsWithSpillFiles.insert(incidentID)
        }
        if let summary = ctx.previousSpillSummary {
            spillSummaryByIncident[incidentID] = summary
        }
        if let protection = ctx.previousProtection {
            spillProtectionByIncident[incidentID] = protection
        }
        if let baseline = ctx.baselineState, preservedStates[incidentID] == nil {
            preservedStates[incidentID] = baseline
            preservedOrder.removeAll { $0 == incidentID }
            preservedOrder.append(incidentID)
        }
        finishTrackedSpillSave(ctx.cleanupToken, incidentID: incidentID, durableForLatestRevision: false)
    }

    /// Returns true when an open (unclosed) materials window currently owns `id` (H34-02).
    static func hasOpenRetainedWindow(for id: UUID) -> Bool {
        retained[id].map { !$0.isClosed } ?? false
    }

    /// Returns true when a closed in-memory preserved state exists for `id` (H34-02).
    static func hasClosedPreservedState(for id: UUID) -> Bool {
        preservedStates[id] != nil
    }

    /// Returns true when a verified on-disk backing exists for a cleanly closed materials window (H35-05).
    static func hasClosedVerifiedBacking(for id: UUID) -> Bool {
        closedVerifiedBackingByIncident[id] != nil
    }

    /// Persists an unsaved general report draft on termination without creating redundant
    /// conflicting empty-sample versions for cleanly closed recovered materials (H34-02, H35-03, H35-05).
    @discardableResult
    static func persistGeneralDraftOnTermination(
        incidentID: UUID,
        notes: String,
        notesEditRevision: UInt64,
        includeDiagnostics: Bool,
        diagnosticsEditRevision: UInt64,
        diagnosticsContentRevision: UInt64,
        explicitDiagnosticsChoice: Bool,
        userEditedDiagnostics: Bool,
        customDiagnostics: String?
    ) -> Bool {
        guard !hasOpenRetainedWindow(for: incidentID),
              activeDiscardRecoveryByIncident[incidentID] == nil else { return false }
        if preservedStates[incidentID] != nil {
            let merged = mergedStateForGeneralDraftTermination(
                incidentID: incidentID,
                notes: notes,
                notesEditRevision: notesEditRevision,
                includeDiagnostics: includeDiagnostics,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                userEditedDiagnostics: userEditedDiagnostics,
                customDiagnostics: customDiagnostics
            )
            // H-01: Update the cached closed preserved state immediately with the merged parent
            // revisions so any subsequent pass or reopened materials window never sees stale notes/opt-out!
            preservedStates[incidentID] = merged
            return persistUnsavedStateOnTermination(for: incidentID, state: merged)
        }
        if let backing = closedVerifiedBackingByIncident[incidentID] {
            // R40 F-03: Always revalidate the cached backing file on disk under `.spill.lock`
            // even when parent metadata matches so a file that disappeared or changed after an
            // earlier cancelled quit is saved again (or preserved if diverged) instead of skipping.
            let parentOverlay = mergedStateForGeneralDraftTermination(
                incidentID: incidentID,
                notes: notes,
                notesEditRevision: notesEditRevision,
                includeDiagnostics: includeDiagnostics,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                userEditedDiagnostics: userEditedDiagnostics,
                customDiagnostics: customDiagnostics
            )
            return persistUnsavedStateOnTermination(for: incidentID, state: parentOverlay, mergeClosedBacking: backing)
        }
        let hasParentEdits = !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || userEditedDiagnostics
        guard hasParentEdits else { return false }
        let state = mergedStateForGeneralDraftTermination(
            incidentID: incidentID,
            notes: notes,
            notesEditRevision: notesEditRevision,
            includeDiagnostics: includeDiagnostics,
            diagnosticsEditRevision: diagnosticsEditRevision,
            diagnosticsContentRevision: diagnosticsContentRevision,
            explicitDiagnosticsChoice: explicitDiagnosticsChoice,
            userEditedDiagnostics: userEditedDiagnostics,
            customDiagnostics: customDiagnostics
        )
        return persistUnsavedStateOnTermination(for: incidentID, state: state)
    }

    /// F-01, F-02 & F-03: Reconciles parent general-report fields against the complete saved
    /// `PreservedMaterialState` using explicit snapshot ownership so an unchanged or updated parent
    /// updates ONLY its owning snapshot (never clobbering an active alternate B or unrelated C),
    /// while propagating strictly newer explicit diagnostics privacy choices across all versions.
    @discardableResult
    private static func applyParentOverlay(
        to target: inout PreservedMaterialState,
        notes: String,
        notesEditRevision: UInt64,
        includeDiagnostics: Bool,
        diagnosticsEditRevision: UInt64,
        diagnosticsContentRevision: UInt64,
        explicitDiagnosticsChoice: Bool,
        userEditedDiagnostics: Bool,
        customDiagnostics: String?
    ) -> Bool {
        var changed = false
        let alts = target.allAlternates
        let preMergeMaxDiagEditRev = max(
            target.diagnosticsEditRevision,
            alts.map(\.diagnosticsEditRevision).max() ?? 0
        )
        let shouldPropagateGlobalExplicitDiag = explicitDiagnosticsChoice && diagnosticsEditRevision > preMergeMaxDiagEditRev

        func updateActiveFields(_ s: inout PreservedMaterialState) {
            if notesEditRevision > s.textEditRevision || (notesEditRevision == s.textEditRevision && !utf8Equal(s.notes, notes)) {
                s.notes = notes
                s.textEditRevision = notesEditRevision
                s.notesCopiedFromParent = true
                changed = true
            }
            if diagnosticsEditRevision > s.diagnosticsEditRevision || (diagnosticsEditRevision == s.diagnosticsEditRevision && (s.includeDiagnostics != includeDiagnostics || (explicitDiagnosticsChoice && !s.explicitDiagnosticsChoice))) {
                s.includeDiagnostics = includeDiagnostics
                s.diagnosticsEditRevision = diagnosticsEditRevision
                s.explicitDiagnosticsChoice = s.explicitDiagnosticsChoice || explicitDiagnosticsChoice
                changed = true
            }
            if diagnosticsContentRevision > s.diagnosticsContentRevision || (diagnosticsContentRevision == s.diagnosticsContentRevision && (!utf8EqualOptional(s.customDiagnostics, customDiagnostics) || (userEditedDiagnostics && !s.userEditedDiagnostics))) {
                s.userEditedDiagnostics = userEditedDiagnostics
                s.customDiagnostics = customDiagnostics
                s.diagnosticsContentRevision = diagnosticsContentRevision
                changed = true
            }
        }

        func updateAlternateFields(_ alt: inout RetainedConflictSnapshot) {
            if notesEditRevision > alt.textEditRevision || (notesEditRevision == alt.textEditRevision && !utf8Equal(alt.notes, notes)) {
                alt.notes = notes
                alt.textEditRevision = notesEditRevision
                alt.notesCopiedFromParent = true
                changed = true
            }
            if diagnosticsEditRevision > alt.diagnosticsEditRevision || (diagnosticsEditRevision == alt.diagnosticsEditRevision && (alt.includeDiagnostics != includeDiagnostics || (explicitDiagnosticsChoice && !alt.explicitDiagnosticsChoice))) {
                alt.includeDiagnostics = includeDiagnostics
                alt.diagnosticsEditRevision = diagnosticsEditRevision
                alt.explicitDiagnosticsChoice = alt.explicitDiagnosticsChoice || explicitDiagnosticsChoice
                changed = true
            }
            if diagnosticsContentRevision > alt.diagnosticsContentRevision || (diagnosticsContentRevision == alt.diagnosticsContentRevision && (!utf8EqualOptional(alt.customDiagnostics, customDiagnostics) || (userEditedDiagnostics && !alt.userEditedDiagnostics))) {
                alt.userEditedDiagnostics = userEditedDiagnostics
                alt.customDiagnostics = customDiagnostics
                alt.diagnosticsContentRevision = diagnosticsContentRevision
                changed = true
            }
        }

        func writeAlternates(_ updated: [RetainedConflictSnapshot]) {
            target.alternateSnapshot = updated.first
            target.additionalAlternates = Array(updated.dropFirst())
        }

        if alts.isEmpty {
            updateActiveFields(&target)
        } else if let ownerID = target.liveParentOwnerSnapshotID {
            if target.activeSnapshotID == ownerID {
                updateActiveFields(&target)
            } else if let altIdx = alts.firstIndex(where: { $0.id == ownerID }) {
                var updatedAlts = alts
                updateAlternateFields(&updatedAlts[altIdx])
                writeAlternates(updatedAlts)
            } else {
                // Owner ID not present in snapshot list (unexpected): never overwrite active or unrelated alternates.
                let hasParentContent = !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || userEditedDiagnostics
                let alreadyMatched = utf8Equal(target.notes, notes) && utf8EqualOptional(target.customDiagnostics, customDiagnostics)
                    || alts.contains { utf8Equal($0.notes, notes) && utf8EqualOptional($0.customDiagnostics, customDiagnostics) }
                if hasParentContent && !alreadyMatched {
                    var updatedAlts = alts
                    let newAlt = RetainedConflictSnapshot(
                        id: ownerID,
                        sampleSlot: MaterialSlot(text: "", originalURL: nil, provenance: "user-edited-fallback-sample", displayName: nil, resources: []),
                        documentSlot: nil,
                        previousDocumentSlot: nil,
                        activeModeIndex: 0,
                        includeDiagnostics: includeDiagnostics,
                        diagnosticsEditRevision: diagnosticsEditRevision,
                        diagnosticsContentRevision: diagnosticsContentRevision,
                        explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                        userEditedDiagnostics: userEditedDiagnostics,
                        customDiagnostics: customDiagnostics,
                        notes: notes,
                        textEditRevision: notesEditRevision,
                        notesCopiedFromParent: true
                    )
                    updatedAlts.append(newAlt)
                    writeAlternates(updatedAlts)
                    changed = true
                }
            }
        } else {
            // Legacy multi-version state without explicit owner ID: require an unambiguous exact match.
            let activeMatches = utf8Equal(target.notes, notes)
                && utf8EqualOptional(target.customDiagnostics, customDiagnostics)
                && target.textEditRevision == notesEditRevision
                && target.diagnosticsContentRevision == diagnosticsContentRevision
            let matchingAltIndices = alts.indices.filter { idx in
                let alt = alts[idx]
                return utf8Equal(alt.notes, notes)
                    && utf8EqualOptional(alt.customDiagnostics, customDiagnostics)
                    && alt.textEditRevision == notesEditRevision
                    && alt.diagnosticsContentRevision == diagnosticsContentRevision
            }
            if activeMatches && matchingAltIndices.isEmpty {
                target.liveParentOwnerSnapshotID = target.activeSnapshotID
                updateActiveFields(&target)
            } else if !activeMatches && matchingAltIndices.count == 1 {
                var updatedAlts = alts
                let idx = matchingAltIndices[0]
                target.liveParentOwnerSnapshotID = updatedAlts[idx].id
                updateAlternateFields(&updatedAlts[idx])
                writeAlternates(updatedAlts)
            } else if !activeMatches && matchingAltIndices.isEmpty {
                let hasParentContent = !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || userEditedDiagnostics
                if hasParentContent {
                    var updatedAlts = alts
                    let newOwnerID = UUID()
                    let newAlt = RetainedConflictSnapshot(
                        id: newOwnerID,
                        sampleSlot: MaterialSlot(text: "", originalURL: nil, provenance: "user-edited-fallback-sample", displayName: nil, resources: []),
                        documentSlot: nil,
                        previousDocumentSlot: nil,
                        activeModeIndex: 0,
                        includeDiagnostics: includeDiagnostics,
                        diagnosticsEditRevision: diagnosticsEditRevision,
                        diagnosticsContentRevision: diagnosticsContentRevision,
                        explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                        userEditedDiagnostics: userEditedDiagnostics,
                        customDiagnostics: customDiagnostics,
                        notes: notes,
                        textEditRevision: notesEditRevision,
                        notesCopiedFromParent: true
                    )
                    if !updatedAlts.contains(where: { $0.matchesRecoveryIdentity(of: newAlt) }) {
                        updatedAlts.append(newAlt)
                        target.liveParentOwnerSnapshotID = newOwnerID
                        writeAlternates(updatedAlts)
                        changed = true
                    }
                }
            }
        }

        if shouldPropagateGlobalExplicitDiag {
            if target.includeDiagnostics != includeDiagnostics
                || target.diagnosticsEditRevision != diagnosticsEditRevision
                || !target.explicitDiagnosticsChoice {
                target.includeDiagnostics = includeDiagnostics
                target.diagnosticsEditRevision = diagnosticsEditRevision
                target.explicitDiagnosticsChoice = true
                changed = true
            }
            var updatedAlts = target.allAlternates
            var altsChanged = false
            for idx in updatedAlts.indices {
                if updatedAlts[idx].includeDiagnostics != includeDiagnostics
                    || updatedAlts[idx].diagnosticsEditRevision != diagnosticsEditRevision
                    || !updatedAlts[idx].explicitDiagnosticsChoice {
                    updatedAlts[idx].includeDiagnostics = includeDiagnostics
                    updatedAlts[idx].diagnosticsEditRevision = diagnosticsEditRevision
                    updatedAlts[idx].explicitDiagnosticsChoice = true
                    altsChanged = true
                }
            }
            if altsChanged {
                writeAlternates(updatedAlts)
                changed = true
            }
        }
        return changed
    }

    /// Builds a coherent `PreservedMaterialState` for an unsaved general report draft on
    /// termination, merging any closed in-memory reproduction materials for `incidentID` (H34-02, F-03).
    static func mergedStateForGeneralDraftTermination(
        incidentID: UUID,
        notes: String,
        notesEditRevision: UInt64,
        includeDiagnostics: Bool,
        diagnosticsEditRevision: UInt64,
        diagnosticsContentRevision: UInt64,
        explicitDiagnosticsChoice: Bool,
        userEditedDiagnostics: Bool,
        customDiagnostics: String?
    ) -> PreservedMaterialState {
        if var existing = preservedStates[incidentID] {
            _ = applyParentOverlay(
                to: &existing,
                notes: notes,
                notesEditRevision: notesEditRevision,
                includeDiagnostics: includeDiagnostics,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                userEditedDiagnostics: userEditedDiagnostics,
                customDiagnostics: customDiagnostics
            )
            existing.stateVersion = UUID()
            return existing
        }
        let freshID = UUID()
        return PreservedMaterialState(
            stateVersion: UUID(),
            activeSnapshotID: freshID,
            liveParentOwnerSnapshotID: freshID,
            sampleSlot: MaterialSlot(text: "", originalURL: nil, provenance: "user-edited-fallback-sample", displayName: nil, resources: []),
            documentSlot: nil,
            previousDocumentSlot: nil,
            activeModeIndex: 0,
            includeDiagnostics: includeDiagnostics,
            diagnosticsEditRevision: diagnosticsEditRevision,
            diagnosticsContentRevision: diagnosticsContentRevision,
            explicitDiagnosticsChoice: explicitDiagnosticsChoice,
            userEditedDiagnostics: userEditedDiagnostics,
            customDiagnostics: customDiagnostics,
            notes: notes,
            textEditRevision: notesEditRevision
        )
    }

    /// Durably writes an unsaved in-memory state (general draft or closed short sample) to the
    /// private spill directory via the tracked termination spill worker. Coalesces ONLY when an
    /// active write carries the exact same edit fingerprint; otherwise queues the newer snapshot
    /// behind the active write and ensures termination waits for the newer snapshot (H34-02, H35-03, H35-05).
    @discardableResult
    static func persistUnsavedStateOnTermination(for id: UUID, state: PreservedMaterialState) -> Bool {
        persistUnsavedStateOnTermination(for: id, state: state, mergeClosedBacking: nil)
    }

    /// Merges newer parent revisions monotonically from `existing` onto `incoming` so a stale
    /// cached state passed during termination can NEVER overwrite newer parent notes or diagnostics
    /// consent already scheduled by an active or queued save (H-01).
    private static func mergingMonotonicParentRevisions(
        incoming: PreservedMaterialState,
        preservingNewerFrom existing: PreservedMaterialState
    ) -> PreservedMaterialState {
        var result = incoming
        if existing.textEditRevision > result.textEditRevision {
            result.notes = existing.notes
            result.textEditRevision = existing.textEditRevision
        }
        if existing.diagnosticsEditRevision > result.diagnosticsEditRevision {
            result.includeDiagnostics = existing.includeDiagnostics
            result.diagnosticsEditRevision = existing.diagnosticsEditRevision
            result.explicitDiagnosticsChoice = result.explicitDiagnosticsChoice || existing.explicitDiagnosticsChoice
        }
        if existing.diagnosticsContentRevision > result.diagnosticsContentRevision {
            result.userEditedDiagnostics = existing.userEditedDiagnostics
            result.customDiagnostics = existing.customDiagnostics
            result.diagnosticsContentRevision = existing.diagnosticsContentRevision
        }
        return result
    }

    @discardableResult
    private static func persistUnsavedStateOnTermination(
        for id: UUID,
        state: PreservedMaterialState,
        mergeClosedBacking: ClosedVerifiedSpillBacking?
    ) -> Bool {
        guard !hasOpenRetainedWindow(for: id) else { return false }
        if let active = activeStandaloneTerminationSpillByIncident[id] {
            if let pending = pendingFollowUpTerminationSpillByIncident[id] {
                let effectiveState = mergingMonotonicParentRevisions(incoming: state, preservingNewerFrom: pending.state)
                let effectiveFingerprint = TerminationSpillFingerprint(effectiveState)
                if pending.fingerprint == effectiveFingerprint {
                    return true
                }
                let replacementToken = Self.beginTrackedSpillSave(for: id)
                pendingFollowUpTerminationSpillByIncident[id] = PendingFollowUpTerminationSpill(
                    token: replacementToken,
                    fingerprint: effectiveFingerprint,
                    state: effectiveState,
                    mergeBacking: mergeClosedBacking ?? pending.mergeBacking
                )
                // Retire superseded queued token without completing the batch (replacementToken is live).
                Self.finishTrackedSpillSave(pending.token, incidentID: id, durableForLatestRevision: true)
                return true
            }
            let effectiveState = mergingMonotonicParentRevisions(incoming: state, preservingNewerFrom: active.state)
            let effectiveFingerprint = TerminationSpillFingerprint(effectiveState)
            if active.fingerprint == effectiveFingerprint {
                return true
            }
            // Cancel the older in-flight write if it has not irrevocably committed yet, and bind a
            // fresh tracked token to the newer snapshot so termination cannot accept the stale write!
            _ = Self.cancelOrMarkTimedOutSpillCommitArbiter(active.arbiter)
            let followUpToken = Self.beginTrackedSpillSave(for: id)
            pendingFollowUpTerminationSpillByIncident[id] = PendingFollowUpTerminationSpill(
                token: followUpToken,
                fingerprint: effectiveFingerprint,
                state: effectiveState,
                mergeBacking: mergeClosedBacking
            )
            return true
        }
        let fingerprint = TerminationSpillFingerprint(state)
        let saveToken = Self.beginTrackedSpillSave(for: id)
        launchStandaloneTerminationSpillWorker(
            for: id,
            state: state,
            fingerprint: fingerprint,
            saveToken: saveToken,
            mergeClosedBacking: mergeClosedBacking
        )
        return true
    }

    private static func launchStandaloneTerminationSpillWorker(
        for id: UUID,
        state: PreservedMaterialState,
        fingerprint: TerminationSpillFingerprint,
        saveToken: UUID,
        mergeClosedBacking: ClosedVerifiedSpillBacking?
    ) {
        let dir = Self.spillDirectory
        let maxEntry = Self.maxSpillEntryBytes
        let maxTotal = Self.maxSpillTotalBytes
        let reader = Self.spillFileReaderForTesting
        let writer = Self.spillFileWriterForTesting
        let remover = Self.spillFileRemoverForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        let protectedForID = Self.protectedFilenames(for: id)
        let requireExclusive = Self.hasUncertainInventory(for: id)
        // H-01: Never treat process memory (`preservedStates`) as a surviving duplicate copy
        // during a termination batch; every saved draft in the batch is a sole durable copy.
        let redundancy = Self.captureQuotaRedundancySnapshot(
            writingIncidentID: id,
            protectedIncidentFilenames: protectedForID,
            isTerminationBatch: true
        )
        let pendingCleanupDebt = Self.pendingSiblingCleanupFilenames(for: id)
        let arbiter = Self.beginSpillCommitArbiter(for: id)
        let workerID = Self.enqueueSpillWork { _ in
            defer { Self.finishSpillCommitArbiter(arbiter) }
            var effectiveState = state
            var effectiveProtected = protectedForID
            var allowedRetirable: Set<String> = []
            var expectedIdentities: [String: RetirableSpillIdentity] = [:]
            var preferredTargetName: String? = nil
            var useExclusive = true
            let useInterprocessLock = (reader == nil && writer == nil && remover == nil && enumerator == nil)

            var backingVerificationStatus: RetirableVerification? = nil
            if let backing = mergeClosedBacking {
                let backingURL = dir.appendingPathComponent(backing.filename)
                let expected = RetirableSpillIdentity(
                    stateVersion: backing.stateVersion,
                    fileRevision: backing.fileRevision
                )
                var loadedMatchedBacking: PreservedMaterialState? = nil
                let loadBackingWork = {
                    let status = Self.verifyRetirableSpillFile(at: backingURL, expected: expected, maxTotalBytes: maxTotal, reader: reader)
                    backingVerificationStatus = status
                    if status == .matches,
                       case .restored(let diskState, _, _) = Self.loadSpillStateOnWorker(at: backingURL, maxTotalBytes: maxTotal, reader: reader) {
                        loadedMatchedBacking = diskState
                    }
                }
                if useInterprocessLock {
                    try? Self.withInterprocessSpillLock(in: dir, enabled: true) {
                        loadBackingWork()
                    }
                } else {
                    loadBackingWork()
                }
                if var diskState = loadedMatchedBacking {
                    // H35-05, F-03 & R40 F-03: Preserve verified material slots and reconcile parent edits
                    // against the FULL saved state using snapshot ownership; skip rewriting when
                    // the verified backing on disk already carries matching parent metadata!
                    let overlayChanged = Self.applyParentOverlay(
                        to: &diskState,
                        notes: state.notes,
                        notesEditRevision: state.textEditRevision,
                        includeDiagnostics: state.includeDiagnostics,
                        diagnosticsEditRevision: state.diagnosticsEditRevision,
                        diagnosticsContentRevision: state.diagnosticsContentRevision,
                        explicitDiagnosticsChoice: state.explicitDiagnosticsChoice,
                        userEditedDiagnostics: state.userEditedDiagnostics,
                        customDiagnostics: state.customDiagnostics
                    )
                    if !overlayChanged {
                        DispatchQueue.main.async {
                            let isCurrentActive = Self.activeStandaloneTerminationSpillByIncident[id]?.token == saveToken
                            if isCurrentActive {
                                Self.activeStandaloneTerminationSpillByIncident.removeValue(forKey: id)
                            }
                            if isCurrentActive, let followUp = Self.pendingFollowUpTerminationSpillByIncident.removeValue(forKey: id) {
                                let updatedBacking = Self.closedVerifiedBackingByIncident[id] ?? followUp.mergeBacking
                                Self.launchStandaloneTerminationSpillWorker(
                                    for: id,
                                    state: followUp.state,
                                    fingerprint: followUp.fingerprint,
                                    saveToken: followUp.token,
                                    mergeClosedBacking: updatedBacking
                                )
                                Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: true)
                                return
                            }
                            Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: true)
                        }
                        return
                    }
                    diskState.stateVersion = UUID()
                    effectiveState = diskState
                    allowedRetirable = [backing.filename]
                    expectedIdentities = [backing.filename: expected]
                    preferredTargetName = backing.filename
                    useExclusive = false
                } else if backingVerificationStatus != .absent {
                    // R40 F-03: Preserve an externally modified or unreadable backing file while
                    // saving our in-memory draft to a fresh exclusive versioned file.
                    effectiveProtected.insert(backing.filename)
                }
            }

            let outcome = Self.writeSpillStateOnWorker(
                effectiveState,
                for: id,
                protectedIncidentFilenames: effectiveProtected,
                allowedRetirableFilenames: allowedRetirable,
                expectedRetirableIdentities: expectedIdentities,
                pendingCleanupDebtNames: pendingCleanupDebt,
                requireExclusiveFreshDestination: requireExclusive,
                preferredTargetName: preferredTargetName,
                commitArbiter: arbiter,
                useExclusiveVersionedFilename: useExclusive,
                dir: dir,
                maxEntryBytes: maxEntry,
                maxTotalBytes: maxTotal,
                redundancy: redundancy,
                reader: reader,
                writer: writer,
                remover: remover,
                enumerator: enumerator
            )
            var wroteURL: URL? = nil
            var wroteFileRev: BoundedFileReader.FileRevisionSnapshot? = nil
            var failedRetirements: [PendingSiblingCleanupItem] = []
            var unexpectedSiblings: [String] = []
            if case .succeeded(let url, let fileRev, _, let failed, let unexpected) = outcome {
                wroteURL = url
                wroteFileRev = fileRev
                failedRetirements = failed
                unexpectedSiblings = unexpected
            }
            DispatchQueue.main.async {
                let wrote = (wroteURL != nil)
                if !wrote, let status = backingVerificationStatus, status != .matches {
                    Self.closedVerifiedBackingByIncident.removeValue(forKey: id)
                }
                if let wroteURL {
                    Self.incidentsWithSpillFiles.insert(id)
                    if let writtenVer = effectiveState.stateVersion {
                        Self.durableClosedStateVersionByIncident[id] = writtenVer
                    }
                    if !unexpectedSiblings.isEmpty {
                        var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                        rec.protectedFilenames.formUnion(unexpectedSiblings)
                        Self.spillProtectionByIncident[id] = rec
                    }
                    Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                    Self.recordSpillSummary(
                        Self.spillSummary(for: effectiveState),
                        for: id,
                        mergeWithExisting: !effectiveProtected.isEmpty || !unexpectedSiblings.isEmpty
                    )
                    // H-04: Record verified disk backing for EVERY clean standalone quit save
                    // (including the initial notes-only save when `mergeClosedBacking == nil`) so
                    // a cancelled quit reuses or conditionally replaces it on the next quit instead
                    // of spawning duplicate conflict files.
                    if unexpectedSiblings.isEmpty && failedRetirements.isEmpty {
                        Self.closedVerifiedBackingByIncident[id] = ClosedVerifiedSpillBacking.from(
                            filename: wroteURL.lastPathComponent,
                            fileRevision: wroteFileRev,
                            state: effectiveState
                        )
                        // H-07: Retire ONLY the matching in-memory preserved revision once its
                        // verified disk backing is recorded so retrying a cancelled quit reuses
                        // or conditionally replaces that backing instead of creating duplicates.
                        if Self.preservedStates[id]?.stateVersion == state.stateVersion {
                            Self.preservedStates.removeValue(forKey: id)
                            Self.preservedOrder.removeAll { $0 == id }
                        }
                    }
                }
                let isCurrentActive = Self.activeStandaloneTerminationSpillByIncident[id]?.token == saveToken
                if isCurrentActive {
                    Self.activeStandaloneTerminationSpillByIncident.removeValue(forKey: id)
                }
                if isCurrentActive, let followUp = Self.pendingFollowUpTerminationSpillByIncident.removeValue(forKey: id) {
                    // H35-03: Promote the newer queued snapshot BEFORE settling the superseded
                    // write's token so termination waits strictly for the newer snapshot!
                    let updatedBacking = Self.closedVerifiedBackingByIncident[id] ?? followUp.mergeBacking
                    Self.launchStandaloneTerminationSpillWorker(
                        for: id,
                        state: followUp.state,
                        fingerprint: followUp.fingerprint,
                        saveToken: followUp.token,
                        mergeClosedBacking: updatedBacking
                    )
                    Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: true)
                    return
                }
                Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: wrote)
            }
        }
        Self.activeStandaloneTerminationSpillByIncident[id] = ActiveStandaloneTerminationSpill(
            token: saveToken,
            fingerprint: fingerprint,
            state: state,
            arbiter: arbiter,
            workerID: workerID
        )
        Self.attachWorkerID(workerID, to: arbiter)
    }

    /// Persists any remaining closed in-memory `preservedStates` entries containing unsaved user
    /// content that are not already open or actively being persisted on termination (H34-02, H-01).
    @discardableResult
    static func persistClosedPreservedMaterialsOnTermination(excluding handledIncidentIDs: Set<UUID> = []) -> UInt64? {
        var startedAny = false
        for (id, state) in preservedStates {
            guard !handledIncidentIDs.contains(id),
                  activeDiscardRecoveryByIncident[id] == nil,
                  !hasOpenRetainedWindow(for: id),
                  activeStandaloneTerminationSpillByIncident[id] == nil,
                  pendingFollowUpTerminationSpillByIncident[id] == nil,
                  spillingEvictedStates[id] == nil else { continue }
            // R41 F-01: Track exact-revision durability separately from `incidentsWithSpillFiles`
            // (which is set on uncertain probe timeouts even when no file exists for this edit).
            let exactRevisionDurableOnDisk: Bool = {
                guard unresolvedFailedSpillByIncident[id] == nil,
                      let version = state.stateVersion else { return false }
                return durableClosedStateVersionByIncident[id] == version
            }()
            guard !exactRevisionDurableOnDisk else { continue }
            // R41 F-04: Preserve non-empty delimiter-only raw samples (e.g. `\t\t\n\t\t\n`) too!
            let hasContent = !state.sampleSlot.text.isEmpty
                || (state.documentSlot.map { !$0.text.isEmpty || !$0.resources.isEmpty } ?? false)
                || (state.previousDocumentSlot.map { !$0.text.isEmpty || !$0.resources.isEmpty } ?? false)
                || !state.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || state.userEditedDiagnostics
                || !state.allAlternates.isEmpty
            guard hasContent else { continue }
            if persistUnsavedStateOnTermination(for: id, state: state) {
                startedAny = true
            }
        }
        return startedAny ? capturePendingSpillSaveBatchID() : nil
    }

    enum RecoveredDraftReadResult {
        case loaded(PreservedMaterialState, hasDamagedSibling: Bool)
        case multipleCandidates(count: Int, hasDamagedSibling: Bool)
        case empty
        case failed(Error?)
    }

    /// Loads spilled `PreservedMaterialState` candidates for `incidentID` off-main with explicit
    /// multi-version conflict and failure reporting so parent restoration never claims success
    /// before saved bytes arrive, never fails silently, and never picks an older draft when
    /// multiple distinct versions exist on disk (H34-02, R41 F-16, R46 Host F-03).
    static func readRecoveredDraftStateResultAsync(
        for incidentID: UUID,
        completion: @escaping (RecoveredDraftReadResult) -> Void
    ) {
        let dir = Self.spillDirectory
        let maxTotal = Self.maxSpillTotalBytes
        let reader = Self.spillFileReaderForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        DispatchQueue.global(qos: .userInitiated).async {
            let urls: [URL]
            do {
                urls = try Self.listIncidentSpillURLsOnWorker(for: incidentID, in: dir, enumerator: enumerator)
            } catch {
                DispatchQueue.main.async {
                    completion(.failed(error))
                }
                return
            }
            var distinctRestored: [PreservedMaterialState] = []
            var firstError: Error? = nil
            for url in urls {
                switch Self.loadSpillStateOnWorker(at: url, maxTotalBytes: maxTotal, reader: reader) {
                case .restored(let state, _, _):
                    if !distinctRestored.contains(where: { $0.matchesRecoveryIdentityAndParentOwner(of: state) }) {
                        distinctRestored.append(state)
                    }
                case .unreadable(let err, _):
                    if firstError == nil { firstError = err }
                case .absent:
                    continue
                }
            }
            DispatchQueue.main.async {
                if distinctRestored.count >= 2 {
                    completion(.multipleCandidates(count: distinctRestored.count, hasDamagedSibling: firstError != nil))
                } else if let single = distinctRestored.first {
                    completion(.loaded(single, hasDamagedSibling: firstError != nil))
                } else if let firstError {
                    completion(.failed(firstError))
                } else {
                    completion(.empty)
                }
            }
        }
    }

    /// Loads the newest readable spilled `PreservedMaterialState` for `incidentID` off-main so
    /// restoring a recovered general draft recovers notes/diagnostics even before a materials window opens (H34-02).
    static func readRecoveredDraftStateAsync(
        for incidentID: UUID,
        completion: @escaping (PreservedMaterialState?) -> Void
    ) {
        readRecoveredDraftStateResultAsync(for: incidentID) { result in
            if case .loaded(let state, _) = result {
                completion(state)
            } else {
                completion(nil)
            }
        }
    }

    /// Starts tracked asynchronous spill saves for any open materials windows whose in-memory
    /// content exceeds the RAM preservation budget or has dirty edits newer than its adopted
    /// backing spill file on disk — AND registers bounded termination wait tokens for any open
    /// window whose initial/retry spill probe is still in flight so Quit never drops in-RAM edits
    /// while disk drafts are being listed (H20-03, H21-04).
    @discardableResult
    static func beginSpillSavesForOpenWindowsOnTermination() -> UInt64? {
        for window in Array(retained.values) {
            if activeDiscardRecoveryByIncident[window.draft.incident.id] != nil {
                continue
            }
            if !window.isClosed && (!window.hasCompletedInitialSpillProbe || window.isSpillRestoreInFlight) {
                window.registerTerminationWaitForInFlightProbe()
            } else {
                _ = window.startSpillSaveIfNeededForTermination()
            }
        }
        return capturePendingSpillSaveBatchID()
    }

    /// Unlocks any open materials windows stalled in a spill save or probe wait when app
    /// termination is cancelled so editing, manual rescue, alternate switching, and close remain
    /// immediately usable while retaining dirty state, respecting already-irrevocable commits,
    /// and rotating only the affected worker queue (`H23-01`, `H23-19`, `H24-01`, `H24-16`).
    static func thawAfterCancelledTermination() {
        for window in Array(retained.values) where !window.isClosed {
            let id = window.draft.incident.id
            if window.isSpillSaveInFlight {
                window.activeSpillSaveWatchdog?.cancel()
                window.activeSpillSaveWatchdog = nil
                var committedInfo: (url: URL, fileRevision: BoundedFileReader.FileRevisionSnapshot?)? = nil
                if let arbiter = window.activeSpillCommitArbiter {
                    committedInfo = cancelOrMarkTimedOutSpillCommitArbiter(arbiter)
                    window.activeSpillCommitArbiter = nil
                } else {
                    invalidateActiveSpillCommitArbiters(for: id)
                }
                let stalledWorkerID = window.activeSpillSaveWorkerID
                window.activeSpillSaveWorkerID = nil
                window.spillSaveOperationToken &+= 1
                let capturedOpTokenAfterThaw = window.spillSaveOperationToken
                window.isSpillSaveInFlight = false
                if let committedInfo, let committedState = window.activeSpillSavePendingState {
                    incidentsWithSpillFiles.insert(id)
                    window.adoptedBackingSpillOnDisk = (
                        filename: committedInfo.url.lastPathComponent,
                        state: committedState,
                        fileRevision: committedInfo.fileRevision
                    )
                    window.hasDirtyOriginFromProtectedDiskSpill = false
                    window.pendingMissingBackingFilename = nil
                    if committedInfo.fileRevision == nil {
                        window.scheduleBackgroundBackingRevisionRefresh(
                            for: committedInfo.url,
                            expectedOpToken: capturedOpTokenAfterThaw
                        )
                    }
                } else {
                    window.hadSpillSaveFailureBeforeManualRescue = true
                }
                window.activeSpillSavePendingState = nil
                if let token = window.activeTrackedSpillSaveToken {
                    window.activeTrackedSpillSaveToken = nil
                    finishTrackedSpillSave(token, incidentID: id, durableForLatestRevision: committedInfo != nil)
                } else if committedInfo == nil {
                    unresolvedFailedSpillByIncident[id] = UnresolvedSpillFailureMarker(batchID: currentSpillSaveBatchID, token: nil)
                }
                rotateSpillIOQueueAfterTimeout(forWorkerID: stalledWorkerID)
                if committedInfo == nil {
                    window.setStatus(.key("Automatic local storage failed. Save a manual copy, keep this window open, or discard these edits.", tone: .warning))
                }
                window.updateActionAvailability()
            }
            if !window.terminationProbeWaitTokens.isEmpty {
                let tokens = window.terminationProbeWaitTokens
                window.terminationProbeWaitTokens.removeAll()
                for token in tokens {
                    // H25-12: Cancelling quit during an in-flight probe wait must NOT record a
                    // persistent spill write failure against the incident!
                    finishTrackedSpillSave(token, incidentID: id, durableForLatestRevision: false, cancelledWaitOnly: true)
                }
            }
        }
        // H35-03: Also cancel/detach any in-flight standalone general-draft termination spills
        // when quit is cancelled so editing before a second quit schedules a fresh write and
        // never coalesces onto or accepts the cancelled quit's stale write!
        if !activeStandaloneTerminationSpillByIncident.isEmpty || !pendingFollowUpTerminationSpillByIncident.isEmpty {
            let activeSnapshot = activeStandaloneTerminationSpillByIncident
            activeStandaloneTerminationSpillByIncident.removeAll()
            let pendingSnapshot = pendingFollowUpTerminationSpillByIncident
            pendingFollowUpTerminationSpillByIncident.removeAll()
            for (id, pending) in pendingSnapshot {
                finishTrackedSpillSave(pending.token, incidentID: id, durableForLatestRevision: false, cancelledWaitOnly: true)
            }
            for (id, active) in activeSnapshot {
                _ = cancelOrMarkTimedOutSpillCommitArbiter(active.arbiter)
                rotateSpillIOQueueAfterTimeout(forWorkerID: active.workerID)
                finishTrackedSpillSave(active.token, incidentID: id, durableForLatestRevision: false, cancelledWaitOnly: true)
            }
        }
    }

    /// Captures the active or unresolved failed spill-save batch ID synchronously on the
    /// main thread so quit termination never misses a failure queued ahead of waiter registration (H17-04, H18-07, H22-43).
    static func capturePendingSpillSaveBatchID() -> UInt64? {
        if let active = activeSpillSaveBatchID {
            return active
        }
        if !activeSpillSaveTokens.isEmpty
            || retained.values.contains(where: { $0.isSpillSaveInFlight || !$0.hasCompletedInitialSpillProbe || $0.isSpillRestoreInFlight }) {
            return currentSpillSaveBatchID
        }
        let maxDirty = unresolvedFailedSpillByIncident.values.map(\.batchID).max()
        let maxCleanup = unresolvedCleanupFailuresByIncident.values.map(\.batchID).max()
        let maxUnclaimed = unresolvedUnclaimedDiscardByIncident.values.map(\.marker.batchID).max()
        return [maxDirty, maxCleanup, maxUnclaimed].compactMap { $0 }.max()
    }

    private static func beginTrackedSpillSave(
        for incidentID: UUID,
        isCleanupOnly: Bool = false,
        isProbeWait: Bool = false,
        isUnclaimedDiscard: Bool = false
    ) -> UUID {
        let token = UUID()
        if activeSpillSaveTokens.isEmpty {
            currentSpillSaveBatchID &+= 1
            activeSpillSaveBatchID = currentSpillSaveBatchID
            activeSpillSaveHadFailureOrDirtyEdit = false
        }
        let batchID = activeSpillSaveBatchID ?? currentSpillSaveBatchID
        activeSpillSaveTokens[token] = (
            batchID: batchID,
            incidentID: incidentID,
            isCleanupOnly: isCleanupOnly,
            isProbeWait: isProbeWait,
            isUnclaimedDiscard: isUnclaimedDiscard
        )
        return token
    }

    private static func finishTrackedSpillSave(
        _ token: UUID,
        incidentID: UUID,
        durableForLatestRevision: Bool,
        cancelledWaitOnly: Bool = false,
        preMutationInventoryMismatch: Bool = false
    ) {
        // H24-14: Require removing an ACTIVE token before mutating failure markers or concurrent
        // batch outcomes so a late superseded completion after watchdog/discard/dealloc can NEVER
        // restore a quit warning for a discarded draft or poison a sibling batch!
        guard let removed = activeSpillSaveTokens.removeValue(forKey: token) else {
            return
        }
        let finishedBatchID = removed.batchID
        let resolvedIncidentID = removed.incidentID
        let isCleanupOnly = removed.isCleanupOnly
        let isProbeWait = removed.isProbeWait
        let isUnclaimedDiscard = removed.isUnclaimedDiscard
        if cancelledWaitOnly {
            // H25-12: Canceling quit during an in-flight lookup ends this termination wait
            // without recording a persistent write failure for the incident.
            activeSpillSaveHadFailureOrDirtyEdit = true
        } else if !durableForLatestRevision {
            activeSpillSaveHadFailureOrDirtyEdit = true
            let marker = UnresolvedSpillFailureMarker(batchID: finishedBatchID, token: token)
            if isUnclaimedDiscard {
                unresolvedUnclaimedDiscardByIncident[resolvedIncidentID] = (
                    marker: marker,
                    preMutationInventoryMismatch: preMutationInventoryMismatch
                )
            } else if isCleanupOnly {
                unresolvedCleanupFailuresByIncident[resolvedIncidentID] = marker
            } else {
                unresolvedFailedSpillByIncident[resolvedIncidentID] = marker
            }
        } else {
            // Clear ONLY this incident's failure marker; never erase another incident's unresolved
            // dirty revision OR clear a real write failure when a probe-wait settles (H18-07, H22-43, H25-12).
            if isUnclaimedDiscard {
                unresolvedUnclaimedDiscardByIncident.removeValue(forKey: resolvedIncidentID)
            } else if isCleanupOnly {
                unresolvedCleanupFailuresByIncident.removeValue(forKey: resolvedIncidentID)
            } else if !isProbeWait {
                unresolvedFailedSpillByIncident.removeValue(forKey: resolvedIncidentID)
            }
        }
        guard activeSpillSaveTokens.isEmpty else { return }
        let batchOK = !activeSpillSaveHadFailureOrDirtyEdit
        activeSpillSaveHadFailureOrDirtyEdit = false
        activeSpillSaveBatchID = nil
        spillBatchOutcomes[finishedBatchID] = batchOK
        if spillBatchOutcomes.count > 64, let oldestKey = spillBatchOutcomes.keys.min() {
            spillBatchOutcomes.removeValue(forKey: oldestKey)
        }
        let overallOK = batchOK
            && unresolvedFailedSpillByIncident.isEmpty
            && unresolvedCleanupFailuresByIncident.isEmpty
            && unresolvedUnclaimedDiscardByIncident.isEmpty
        let waiters = spillSaveTerminationWaiters
        spillSaveTerminationWaiters.removeAll()
        for waiter in waiters {
            waiter.timer.cancel()
            DispatchQueue.main.async { waiter.completion(overallOK) }
        }
    }

    /// Waits up to `timeout` for all active oversized material spill saves to produce durable
    /// snapshots matching the latest window revisions AND verifies zero other incidents retain
    /// unresolved failed/dirty revisions before approving app termination (H16-16, H17-04, H18-07, H22-43).
    static func waitForPendingSpillSavesAsync(
        forBatchID batchID: UInt64? = nil,
        timeout: TimeInterval,
        completion: @escaping (Bool) -> Void
    ) {
        let registerOnMain: () -> Void = {
            let hasActiveWork = !activeSpillSaveTokens.isEmpty || retained.values.contains(where: { $0.isSpillSaveInFlight })
            if !hasActiveWork {
                let batchOK: Bool
                if let batchID, let recorded = spillBatchOutcomes[batchID] {
                    batchOK = recorded
                } else {
                    batchOK = true
                }
                let overallOK = batchOK
                    && unresolvedFailedSpillByIncident.isEmpty
                    && unresolvedCleanupFailuresByIncident.isEmpty
                    && unresolvedUnclaimedDiscardByIncident.isEmpty
                DispatchQueue.main.async { completion(overallOK) }
                return
            }
            if let batchID,
               let settledOK = spillBatchOutcomes[batchID],
               activeSpillSaveBatchID != batchID {
                let overallOK = settledOK
                    && unresolvedFailedSpillByIncident.isEmpty
                    && unresolvedCleanupFailuresByIncident.isEmpty
                    && unresolvedUnclaimedDiscardByIncident.isEmpty
                DispatchQueue.main.async { completion(overallOK) }
                return
            }
            let waiterID = UUID()
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + max(0.05, timeout))
            timer.setEventHandler {
                if let idx = spillSaveTerminationWaiters.firstIndex(where: { $0.id == waiterID }) {
                    let removed = spillSaveTerminationWaiters.remove(at: idx)
                    removed.timer.cancel()
                    removed.completion(false)
                }
            }
            spillSaveTerminationWaiters.append((id: waiterID, batchID: batchID, timer: timer, completion: completion))
            timer.resume()
        }
        if Thread.isMainThread {
            registerOnMain()
        } else {
            DispatchQueue.main.async(execute: registerOnMain)
        }
    }

    /// Serializes all non-empty user-edited local reproduction material slots for `incidentID`
    /// (from open window, RAM archive, mid-eviction cache, or disk spills) into a private
    /// Markdown supplement so saving an evicted oldest draft never strands its sole reproduction
    /// Monotonic per-incident material edit revision tracked independently from parent report
    /// revisions so slow archive saves and Discard Draft retries never silently drop newer edits
    /// in an open material editor (H19-02, H19-06).
    private static var materialEditRevisionByIncident: [UUID: UInt64] = [:]

    static func currentMaterialEditRevision(for incidentID: UUID) -> UInt64 {
        materialEditRevisionByIncident[incidentID] ?? 0
    }

    private static func bumpMaterialEditRevision(for incidentID: UUID) {
        materialEditRevisionByIncident[incidentID, default: 0] &+= 1
    }

    /// Exact disk material inventory captured at export assembly time so automatic post-export
    /// cleanup (and its retries) never delete a newer or modified sibling absent from the export (H26-03).
    struct ExportedMaterialInventory: Equatable {
        struct DiskEntry: Equatable {
            let filename: String
            let stateVersion: UUID?
            let fileRevision: BoundedFileReader.FileRevisionSnapshot?
        }
        let persistentMaterialVersionDigest: String
        let diskEntries: [DiskEntry]
    }

    struct MaterialExportSupplement {
        let markdown: String?
        let capturedMaterialEditRevision: UInt64
        let persistentMaterialVersionDigest: String
        let selectedResourceNames: [String]
        let hasDistinctAlternateDiagnostics: Bool
        let hasUncoveredIndependentNotes: Bool
        let hasUncoveredRawSlots: Bool
        let exportedInventory: ExportedMaterialInventory
        var hasSelectedResources: Bool { !selectedResourceNames.isEmpty }
    }

    /// True when the incident currently has selected local resource attachments in its open
    /// editor, preserved RAM archive, or disk-only spill (treating unknown disk-only metadata
    /// conservatively, H19-10, H21-05).
    static func hasSelectedResources(for incidentID: UUID) -> Bool {
        if let open = retained[incidentID] {
            if !(open.documentSlot?.resources.isEmpty ?? true)
                || !(open.previousDocumentSlot?.resources.isEmpty ?? true)
                || open.retainedAlternates.contains(where: { !($0.documentSlot?.resources.isEmpty ?? true) || !($0.previousDocumentSlot?.resources.isEmpty ?? true) }) {
                return true
            }
            return false
        }
        if let preserved = preservedStates[incidentID] ?? spillingEvictedStates[incidentID] {
            if !(preserved.documentSlot?.resources.isEmpty ?? true)
                || !(preserved.previousDocumentSlot?.resources.isEmpty ?? true)
                || preserved.allAlternates.contains(where: { !($0.documentSlot?.resources.isEmpty ?? true) || !($0.previousDocumentSlot?.resources.isEmpty ?? true) }) {
                return true
            }
        }
        if incidentsWithSpillFiles.contains(incidentID) || hasProtectedSpill(for: incidentID) {
            if let summary = spillSummaryByIncident[incidentID] {
                if !summary.isKnown || summary.hasSelectedResources {
                    return true
                }
            } else {
                return true
            }
        }
        return false
    }

    /// sample while strictly respecting excluded diagnostics (H18-03, H19-02, H19-04, H19-05, H19-10).
    static func readMaterialMarkdownSupplementAsync(
        for incidentID: UUID,
        completion: @escaping (Result<String?, Error>) -> Void
    ) {
        readMaterialExportSupplementAsync(for: incidentID) { result in
            completion(result.map(\.markdown))
        }
    }

    /// Test hook overriding the bounded timeout for `readMaterialExportSupplementAsync` (H-06).
    static var materialExportSupplementTimeoutForTesting: TimeInterval?

    static func readMaterialExportSupplementAsync(
        for incidentID: UUID,
        parentNotes: String? = nil,
        parentNotesEditRevision: UInt64? = nil,
        parentIncludeDiagnostics: Bool? = nil,
        parentDiagnostics: String? = nil,
        forceDiskScan: Bool = false,
        timeout: TimeInterval? = nil,
        completion: @escaping (Result<MaterialExportSupplement, Error>) -> Void
    ) {
        let capturedMaterialRev = currentMaterialEditRevision(for: incidentID)
        let parentNotesHasContent = !(parentNotes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let allowDiagnosticsCheck = (parentIncludeDiagnostics != false)
        func computePersistentDigest(from states: [PreservedMaterialState]) -> String {
            guard !states.isEmpty else { return Self.textCoverageSignature("empty") }
            func snapshotSignature(_ snap: RetainedConflictSnapshot) -> String {
                let resNames = (snap.documentSlot?.resources.map(\.lastPathComponent) ?? [])
                    + (snap.previousDocumentSlot?.resources.map(\.lastPathComponent) ?? [])
                let parts: [String] = [
                    Self.textCoverageSignature(snap.sampleSlot.text),
                    snap.documentSlot.map { Self.textCoverageSignature($0.text) } ?? "",
                    snap.previousDocumentSlot.map { Self.textCoverageSignature($0.text) } ?? "",
                    Self.textCoverageSignature(snap.notes),
                    snap.includeDiagnostics ? "1" : "0",
                    snap.userEditedDiagnostics ? "1" : "0",
                    snap.customDiagnostics.map { Self.textCoverageSignature($0) } ?? "",
                    resNames.sorted().joined(separator: ",")
                ]
                return Self.textCoverageSignature(parts.joined(separator: "\u{0}"))
            }
            let stateSigs = states.map { st -> String in
                let ver = st.stateVersion?.uuidString ?? "no-ver"
                let snaps = st.allDistinctSnapshots().map(snapshotSignature).sorted().joined(separator: "|")
                return Self.textCoverageSignature("\(ver)\u{0}\(snaps)")
            }.sorted()
            return Self.textCoverageSignature(stateSigs.joined(separator: "\n"))
        }
        func buildSupplement(
            from states: [PreservedMaterialState],
            skippedAdoptedDiskStates: [PreservedMaterialState] = [],
            diskEntries: [ExportedMaterialInventory.DiskEntry] = []
        ) -> MaterialExportSupplement {
            var sections: [String] = []
            // H22-37 & H25-10: Deduplicate by exact raw UTF-8 byte digest so canonically equivalent
            // NFC/NFD variants and Markdown indentation differences are never collapsed!
            var seenBodies: Set<String> = []
            var seenNotes: Set<String> = []
            if parentNotesHasContent, let parentNotes {
                seenNotes.insert(Self.textCoverageSignature(parentNotes))
            }
            var selectedNames: [String] = []
            var seenResourceNames: Set<String> = []
            var hasDistinctAlternateDiag = false
            var seenDiagDigests: Set<String> = []
            if allowDiagnosticsCheck, let parentDiagnostics {
                let trimmedParent = parentDiagnostics.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedParent.isEmpty {
                    seenDiagDigests.insert(Self.textCoverageSignature(parentDiagnostics))
                }
            }
            func checkAlternateDiagnostics(
                includeDiag: Bool,
                userEditedDiag: Bool,
                customDiag: String?,
                isAlternateSnapshot: Bool
            ) {
                guard let customDiag else { return }
                guard !customDiag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                // H33-02: Evaluate user-edited diagnostic text independently of `includeDiag` so
                // an alternate with excluded user edits (`D1`) is still retained when the parent
                // exports different diagnostics (`D2`) — while keeping excluded diagnostics out of the file!
                guard includeDiag || userEditedDiag else { return }
                let digest = Self.textCoverageSignature(customDiag)
                // H23-05 & H29-02: Evaluate whether unique diagnostic edits remain absent from the
                // exported bytes INDEPENDENTLY of `parentIncludeDiagnostics`! Respect the parent's
                // opt-out in the exported file (never emit diagnostics here), while retaining the
                // draft whenever an alternate or saved state holds unique diagnostic edits not
                // covered by the export.
                if !allowDiagnosticsCheck {
                    if isAlternateSnapshot || userEditedDiag {
                        hasDistinctAlternateDiag = true
                    } else if let parentDiagnostics {
                        if !customDiag.utf8.elementsEqual(parentDiagnostics.utf8) {
                            hasDistinctAlternateDiag = true
                        }
                    } else {
                        hasDistinctAlternateDiag = true
                    }
                } else if let parentDiagnostics {
                    if !customDiag.utf8.elementsEqual(parentDiagnostics.utf8) {
                        hasDistinctAlternateDiag = true
                    }
                } else {
                    if !seenDiagDigests.isEmpty && !seenDiagDigests.contains(digest) {
                        hasDistinctAlternateDiag = true
                    }
                }
                seenDiagDigests.insert(digest)
            }
            func recordResources(from slot: MaterialSlot?) {
                guard let slot else { return }
                for url in slot.resources {
                    let name = url.lastPathComponent
                    if !name.isEmpty, seenResourceNames.insert(name).inserted {
                        selectedNames.append(name)
                    }
                }
            }
            var seenRawSlotTexts: Set<String> = []
            func appendSlot(_ heading: String, _ slot: MaterialSlot?) {
                guard let slot else { return }
                recordResources(from: slot)
                // R41 F-04: Preserve EVERY non-empty raw slot verbatim — including delimiter-only
                // TSV samples like `\t\t\n\t\t\n` that would trim to empty!
                guard !slot.text.isEmpty else { return }
                let rawSig = Self.textCoverageSignature(slot.text)
                let key = Self.textCoverageSignature("\(heading)\u{0}\(slot.text)")
                seenRawSlotTexts.insert(rawSig)
                guard seenBodies.insert(key).inserted else { return }
                let nameSuffix = slot.displayName.map { " (\($0))" } ?? ""
                sections.append("### \(heading)\(nameSuffix)\n\n\(slot.text)")
            }
            func appendUniqueNotes(
                _ heading: String,
                _ rawNotes: String,
                noteEditRevision: UInt64,
                isAutoCopiedParentNotes: Bool
            ) {
                // H33-07, H34-01 & R40 F-01: Suppress superseded older copies of the parent note
                // (`isAutoCopiedParentNotes == true`, whether currently active or rotated into an
                // alternate) so partial redaction or clearing of parent notes never reinserts
                // removed text on export. Independently retained Keep Both notes
                // (`isAutoCopiedParentNotes == false`, whether alternate OR rotated into active
                // view via Switch Saved Draft) remain included when parent notes have content.
                if let parentNotesEditRevision, noteEditRevision < parentNotesEditRevision {
                    if isAutoCopiedParentNotes || !parentNotesHasContent {
                        return
                    }
                }
                guard !rawNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      seenNotes.insert(Self.textCoverageSignature(rawNotes)).inserted else { return }
                sections.append("### \(heading)\n\n\(rawNotes)")
            }
            for (idx, st) in states.enumerated() {
                let prefix = states.count > 1 ? "Version \(idx + 1) — " : ""
                appendSlot("\(prefix)Failed fragment", st.sampleSlot)
                appendSlot("\(prefix)Complete document", st.documentSlot)
                appendSlot("\(prefix)Previous document", st.previousDocumentSlot)
                appendUniqueNotes(
                    "\(prefix)Notes",
                    st.notes,
                    noteEditRevision: st.textEditRevision,
                    isAutoCopiedParentNotes: st.notesCopiedFromParent
                )
                checkAlternateDiagnostics(
                    includeDiag: st.includeDiagnostics,
                    userEditedDiag: st.userEditedDiagnostics,
                    customDiag: st.customDiagnostics,
                    isAlternateSnapshot: false
                )
                for (altIdx, alt) in st.allAlternates.enumerated() {
                    let altPrefix = "\(prefix)Saved Draft \(altIdx + 1) — "
                    appendSlot("\(altPrefix)Failed fragment", alt.sampleSlot)
                    appendSlot("\(altPrefix)Complete document", alt.documentSlot)
                    appendSlot("\(altPrefix)Previous document", alt.previousDocumentSlot)
                    appendUniqueNotes(
                        "\(altPrefix)Notes",
                        alt.notes,
                        noteEditRevision: alt.textEditRevision,
                        isAutoCopiedParentNotes: alt.notesCopiedFromParent
                    )
                    checkAlternateDiagnostics(
                        includeDiag: alt.includeDiagnostics,
                        userEditedDiag: alt.userEditedDiagnostics,
                        customDiag: alt.customDiagnostics,
                        isAlternateSnapshot: true
                    )
                }
            }
            // R40 F-01 & R41 F-04: Require coverage of EVERY non-empty independent note AND EVERY
            // non-empty raw slot (including delimiter-only TSV samples) before Save Oldest Draft
            // cleanup is permitted to close the editor or remove backing files.
            var hasUncoveredIndependentNotes = false
            var hasUncoveredRawSlots = false
            func checkSlotCoverage(_ slot: MaterialSlot?) {
                guard let slot, !slot.text.isEmpty else { return }
                if !seenRawSlotTexts.contains(Self.textCoverageSignature(slot.text)) {
                    hasUncoveredRawSlots = true
                }
            }
            for st in states + skippedAdoptedDiskStates {
                checkSlotCoverage(st.sampleSlot)
                checkSlotCoverage(st.documentSlot)
                checkSlotCoverage(st.previousDocumentSlot)
                if !st.notesCopiedFromParent && !st.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !seenNotes.contains(Self.textCoverageSignature(st.notes)) {
                        hasUncoveredIndependentNotes = true
                    }
                }
                for alt in st.allAlternates {
                    checkSlotCoverage(alt.sampleSlot)
                    checkSlotCoverage(alt.documentSlot)
                    checkSlotCoverage(alt.previousDocumentSlot)
                    if !alt.notesCopiedFromParent && !alt.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        if !seenNotes.contains(Self.textCoverageSignature(alt.notes)) {
                            hasUncoveredIndependentNotes = true
                        }
                    }
                }
            }
            // Diagnostic exclusions are strictly preserved: never emit diagnostics sections here (H22-35).
            if !selectedNames.isEmpty {
                let listing = selectedNames.map { "- \($0)" }.joined(separator: "\n")
                sections.append("### Selected Local Resources (not bundled in text export)\n\n\(listing)")
            }
            let markdown = sections.isEmpty ? nil : ("\n\n## Reproduction Materials\n\n" + sections.joined(separator: "\n\n"))
            let persistentDigest = computePersistentDigest(from: states)
            return MaterialExportSupplement(
                markdown: markdown,
                capturedMaterialEditRevision: capturedMaterialRev,
                persistentMaterialVersionDigest: persistentDigest,
                selectedResourceNames: selectedNames,
                hasDistinctAlternateDiagnostics: hasDistinctAlternateDiag,
                hasUncoveredIndependentNotes: hasUncoveredIndependentNotes,
                hasUncoveredRawSlots: hasUncoveredRawSlots,
                exportedInventory: ExportedMaterialInventory(
                    persistentMaterialVersionDigest: persistentDigest,
                    diskEntries: diskEntries
                )
            )
        }

        var inMemoryStates: [PreservedMaterialState] = []
        if let open = retained[incidentID] {
            // H19-05 & H31-04: Treat the live open material editor as authoritative over its own RAM
            // backing snapshot (which `init` already hydrated including any retained alternates)
            // using a stable live export revision that rotates ONLY when export inputs actually
            // change so repeated current-version retries on an unchanged open editor converge cleanly.
            if open.hasUserEditedLocalMaterials {
                inMemoryStates.append(open.stableLiveExportStateSnapshot())
            }
        } else if let preserved = preservedStates[incidentID] ?? spillingEvictedStates[incidentID] {
            inMemoryStates.append(preserved)
        }
        // H25-14: Recovered failed-save records requiring material reassembly after relaunch
        // explicitly scan the incident's spill directory even when process-local sets are empty!
        let mightHaveDiskSpills = forceDiskScan || incidentsWithSpillFiles.contains(incidentID) || hasProtectedSpill(for: incidentID)
        if !mightHaveDiskSpills {
            completion(.success(buildSupplement(from: inMemoryStates)))
            return
        }
        let adoptedSlotVersions = retained[incidentID] != nil ? (activeEditorAdoptedSlotVersions[incidentID] ?? [:]) : [:]
        let liveAdoptedBackingFilename = retained[incidentID]?.adoptedBackingSpillOnDisk?.filename
        let dir = spillDirectory
        let maxTotal = maxSpillTotalBytes
        let reader = spillFileReaderForTesting
        let enumerator = spillDirectoryEnumeratorForTesting
        // H-06: Bound forced disk material scans with a single-settlement deadline so a stalled
        // spill directory enumeration or file read releases DestinationPublicationQueue tickets,
        // ends retry tracking, rotates the stalled worker queue, and rejects late worker callbacks.
        let effectiveTimeout = max(0.05, timeout ?? materialExportSupplementTimeoutForTesting ?? busyOperationTimeout)
        let settleLock = NSLock()
        var settled = false
        var activeWorkerID: UUID? = nil
        var timer: DispatchSourceTimer?
        func settleOnce(_ result: Result<MaterialExportSupplement, Error>, timedOut: Bool) {
            settleLock.lock()
            guard !settled else {
                settleLock.unlock()
                return
            }
            settled = true
            let activeTimer = timer
            timer = nil
            let workerID = activeWorkerID
            settleLock.unlock()
            activeTimer?.cancel()
            DispatchQueue.main.async {
                if timedOut {
                    Self.rotateSpillIOQueueAfterTimeout(forWorkerID: workerID)
                }
                completion(result)
            }
        }
        let deadlineTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        deadlineTimer.schedule(deadline: .now() + effectiveTimeout)
        deadlineTimer.setEventHandler {
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            settleOnce(.failure(timeoutErr), timedOut: true)
        }
        settleLock.lock()
        timer = deadlineTimer
        settleLock.unlock()
        deadlineTimer.resume()

        let workerID = enqueueSpillWork { _ in
            settleLock.lock()
            let alreadySettled = settled
            settleLock.unlock()
            if alreadySettled { return }
            do {
                let urls = try Self.listIncidentSpillURLsOnWorker(for: incidentID, in: dir, enumerator: enumerator)
                var diskStates: [PreservedMaterialState] = []
                var skippedAdoptedDiskStates: [PreservedMaterialState] = []
                var capturedDiskEntries: [ExportedMaterialInventory.DiskEntry] = []
                for url in urls {
                    settleLock.lock()
                    let stop = settled
                    settleLock.unlock()
                    if stop { return }
                    // H19-04, H26-03 & H28-01: Use the bounded spill loader and capture exact
                    // exported `(filename, stateVersion, fileRevision)` identities for automatic
                    // cleanup. A disk file may be skipped from `diskStates` (and still allowed
                    // into `capturedDiskEntries`) ONLY when it is the single currently adopted
                    // backing file represented by `inMemoryStates` — never skip an unchosen
                    // distinct version or allow an unexported file into automatic cleanup!
                    switch Self.loadSpillStateOnWorker(at: url, maxTotalBytes: maxTotal, reader: reader) {
                    case .absent:
                        continue
                    case .restored(let decoded, _, let fileRev):
                        let name = url.lastPathComponent
                        let isLiveAdoptedBacking = !inMemoryStates.isEmpty
                            && liveAdoptedBackingFilename == name
                            && decoded.stateVersion != nil
                            && adoptedSlotVersions[name] == decoded.stateVersion
                        if isLiveAdoptedBacking {
                            skippedAdoptedDiskStates.append(decoded)
                            capturedDiskEntries.append(ExportedMaterialInventory.DiskEntry(
                                filename: name,
                                stateVersion: decoded.stateVersion,
                                fileRevision: fileRev
                            ))
                            continue
                        }
                        diskStates.append(decoded)
                        capturedDiskEntries.append(ExportedMaterialInventory.DiskEntry(
                            filename: name,
                            stateVersion: decoded.stateVersion,
                            fileRevision: fileRev
                        ))
                    case .unreadable(let err, _):
                        throw err
                    }
                }
                let combined = inMemoryStates + diskStates
                settleLock.lock()
                let isLate = settled
                settleLock.unlock()
                if isLate { return }
                let built = buildSupplement(
                    from: combined,
                    skippedAdoptedDiskStates: skippedAdoptedDiskStates,
                    diskEntries: capturedDiskEntries
                )
                settleLock.lock()
                guard !settled else {
                    settleLock.unlock()
                    return
                }
                settled = true
                let activeTimer = timer
                timer = nil
                settleLock.unlock()
                activeTimer?.cancel()
                DispatchQueue.main.async {
                    if !diskStates.isEmpty {
                        incidentsWithSpillFiles.insert(incidentID)
                    }
                    completion(.success(built))
                }
            } catch {
                settleOnce(.failure(error), timedOut: false)
            }
        }
        settleLock.lock()
        activeWorkerID = workerID
        settleLock.unlock()
    }

    /// True when the incident has user-edited open, RAM-archived, mid-eviction, or disk-spilled
    /// reproduction materials so `New Report` and `Restore Previous Draft` preserve its incident UUID (H16-04, H17-06).
    static func hasUserEditedMaterials(for incidentID: UUID) -> Bool {
        if let open = retained[incidentID], open.hasUserEditedLocalMaterials {
            return true
        }
        if let archived = preservedStates[incidentID] ?? spillingEvictedStates[incidentID] {
            if !archived.sampleSlot.text.isEmpty
                || archived.documentSlot != nil
                || archived.previousDocumentSlot != nil
                || !archived.allAlternates.isEmpty {
                return true
            }
        }
        if incidentsWithSpillFiles.contains(incidentID) || hasProtectedSpill(for: incidentID) {
            return true
        }
        return false
    }

    /// True when the incident has unresolved alternate or protected saved drafts (including
    /// disk-only spills or unknown disk metadata) that require explicit confirmation before
    /// parent `Discard Draft` deletes local spill files (H16-18, H21-05).
    static func hasUnresolvedAlternateOrProtectedMaterials(for incidentID: UUID) -> Bool {
        if hasProtectedSpill(for: incidentID) { return true }
        if let open = retained[incidentID],
           (!open.retainedAlternates.isEmpty || open.hasProtectedUnreadableSpill || open.hasSpillConflict) {
            return true
        }
        if let archived = preservedStates[incidentID] ?? spillingEvictedStates[incidentID], !archived.allAlternates.isEmpty {
            return true
        }
        if incidentsWithSpillFiles.contains(incidentID) {
            if let summary = spillSummaryByIncident[incidentID] {
                if !summary.isKnown || summary.hasAlternates {
                    return true
                }
            } else {
                return true
            }
        }
        return false
    }

    private struct DiscardTransactionReconciliationResult {
        var unresolvedIncidentIDs: Set<UUID> = []
        var hadUnparseableOrDirectoryError: Bool = false
    }

    private static func performProductionDiscardRename(
        from src: URL,
        to dst: URL,
        exclusive: Bool,
        hook: ((URL, URL, Bool) -> Int32)?
    ) -> Int32 {
        if let hook {
            let err = hook(src, dst, exclusive)
            if err != 0 {
                errno = err
                return -1
            }
            return 0
        }
        return src.withUnsafeFileSystemRepresentation { srcPath in
            guard let srcPath else { errno = EINVAL; return -1 }
            return dst.withUnsafeFileSystemRepresentation { dstPath in
                guard let dstPath else { errno = EINVAL; return -1 }
                if exclusive {
                    return Darwin.renamex_np(srcPath, dstPath, UInt32(RENAME_EXCL))
                }
                return Darwin.rename(srcPath, dstPath)
            }
        }
    }

    /// Reconciles any interrupted discard staging transactions left in `dir` from an earlier crash
    /// or forced quit (H26-19, H27-09): restores staged drafts when the journal did not reach commit,
    /// finishes unlinking staged drafts when the journal committed, skips active writers' live
    /// transactions, removes completed journals cleanly, and returns per-incident unresolved status
    /// so callers never mistake unresolved staged files for an empty material folder!
    @discardableResult
    private static func reconcileInterruptedDiscardTransactionsLocked(in dir: URL) -> DiscardTransactionReconciliationResult {
        var reconResult = DiscardTransactionReconciliationResult()
        let renameHook = productionDiscardRenameForTesting
        let lstatHook = productionDiscardLstatForTesting
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        } catch {
            if !isNoSuchFileError(error) {
                reconResult.hadUnparseableOrDirectoryError = true
            }
            return reconResult
        }
        func checkLstatErrno(at url: URL) -> Int32 {
            if let lstatHook {
                return lstatHook(url)
            }
            var st = stat()
            return url.withUnsafeFileSystemRepresentation { p -> Int32 in
                guard let p else { return EINVAL }
                return Darwin.lstat(p, &st) == 0 ? 0 : errno
            }
        }
        let activeTxIDs: Set<String> = discardTxLock.withLock { activeDiscardTransactionIDs }
        for txURL in files where txURL.lastPathComponent.hasPrefix(discardTransactionPrefix) && txURL.pathExtension == "json" {
            // R59 H-F12: New writes stay strictly within `maxDiscardTransactionBytes` (1 MiB) via
            // pre-sized batching; recovery permits a bounded 8 MiB read ceiling so any previously
            // written oversized transaction still reconciles cleanly instead of wedging the folder.
            guard let data = try? BoundedFileReader.read(txURL, maxBytes: maxLegacyDiscardTransactionRecoveryBytes, rejectSymlink: true),
                  let tx = try? JSONDecoder().decode(DiscardStagingTransaction.self, from: data),
                  tx.version == 1 else {
                reconResult.hadUnparseableOrDirectoryError = true
                continue
            }
            let txIncidentUUID = UUID(uuidString: tx.incidentID)
            if activeTxIDs.contains(tx.transactionID) {
                if let txIncidentUUID {
                    reconResult.unresolvedIncidentIDs.insert(txIncidentUUID)
                } else {
                    reconResult.hadUnparseableOrDirectoryError = true
                }
                continue
            }
            var allSettled = true
            if tx.committed {
                for entry in tx.entries {
                    if !entry.stagedFilename.contains("/"),
                       entry.stagedFilename.hasPrefix(discardStagePrefix),
                       entry.stagedFilename.hasSuffix(".tmp") {
                        let stagedURL = dir.appendingPathComponent(entry.stagedFilename)
                        do {
                            try FileManager.default.removeItem(at: stagedURL)
                        } catch {
                            if !isNoSuchFileError(error) {
                                allSettled = false
                            }
                        }
                    }
                    if let rbName = entry.rollbackFilename,
                       !rbName.contains("/"),
                       rbName.hasPrefix(discardRollbackPrefix),
                       rbName.hasSuffix(".bak") {
                        let rbURL = dir.appendingPathComponent(rbName)
                        do {
                            try FileManager.default.removeItem(at: rbURL)
                        } catch {
                            if !isNoSuchFileError(error) {
                                allSettled = false
                            }
                        }
                    }
                }
            } else {
                for entry in tx.entries {
                    guard !entry.stagedFilename.contains("/"),
                          entry.stagedFilename.hasPrefix(discardStagePrefix),
                          entry.stagedFilename.hasSuffix(".tmp"),
                          !entry.originalFilename.contains("/"),
                          entry.originalFilename.hasSuffix(".json") else { continue }
                    let stagedURL = dir.appendingPathComponent(entry.stagedFilename)
                    let origURL = dir.appendingPathComponent(entry.originalFilename)
                    let rbURL: URL? = entry.rollbackFilename.flatMap { rbName in
                        guard !rbName.contains("/"),
                              rbName.hasPrefix(discardRollbackPrefix),
                              rbName.hasSuffix(".bak") else { return nil }
                        return dir.appendingPathComponent(rbName)
                    }
                    func restoreFileToOriginal(_ sourceURL: URL) -> Bool {
                        let rc = performProductionDiscardRename(from: sourceURL, to: origURL, exclusive: true, hook: renameHook)
                        if rc == 0 { return true }
                        let renameErr = errno
                        if renameErr == EEXIST, let txIncidentUUID {
                            // A newer draft now occupies `originalFilename`; restore uncommitted staged
                            // draft to a fresh exclusive sibling name so BOTH survive!
                            let fallbackURL = dir.appendingPathComponent(versionedSpillFilename(for: txIncidentUUID))
                            let fallbackRC = performProductionDiscardRename(from: sourceURL, to: fallbackURL, exclusive: true, hook: renameHook)
                            return fallbackRC == 0
                        }
                        return renameErr == ENOENT
                    }
                    // H28-08: Distinguish presence (`0`), confirmed absence (`ENOENT`), and lookup
                    // failure (e.g. `EIO`, `EINVAL`) so a failed staged-file lookup NEVER retires
                    // the only recovery journal!
                    let stagedErrno = checkLstatErrno(at: stagedURL)
                    if stagedErrno == 0 {
                        if restoreFileToOriginal(stagedURL) {
                            if let rbURL {
                                do {
                                    try removeDiscardRollbackFile(at: rbURL)
                                } catch {
                                    if !isNoSuchFileError(error) {
                                        allSettled = false
                                    }
                                }
                            }
                        } else {
                            allSettled = false
                        }
                    } else if stagedErrno == ENOENT {
                        // H28-07: If `stagedURL` was already unlinked before the uncommitted
                        // multi-file transaction crashed, restore from its durable rollback copy!
                        if let rbURL {
                            let rbErrno = checkLstatErrno(at: rbURL)
                            if rbErrno == 0 {
                                if !restoreFileToOriginal(rbURL) {
                                    allSettled = false
                                }
                            } else if rbErrno != ENOENT {
                                allSettled = false
                            }
                        }
                    } else {
                        allSettled = false
                    }
                }
            }
            if allSettled {
                try? FileManager.default.removeItem(at: txURL)
            } else if let txIncidentUUID {
                reconResult.unresolvedIncidentIDs.insert(txIncidentUUID)
            } else {
                reconResult.hadUnparseableOrDirectoryError = true
            }
        }
        return reconResult
    }

    /// Reconciles interrupted discard staging transactions asynchronously at startup (or on demand
    /// in isolated tests) under `.spill.lock` (H26-19, H33-15), reporting whether reconciliation
    /// encountered unresolved transactions or directory errors.
    static func reconcileInterruptedDiscardTransactionsAsync(
        in directory: URL? = nil,
        completion: (() -> Void)? = nil
    ) {
        reconcileInterruptedDiscardTransactionsWithResultAsync(in: directory) { _ in
            completion?()
        }
    }

    static func reconcileInterruptedDiscardTransactionsWithResultAsync(
        in directory: URL? = nil,
        completion: @escaping (_ hadIncompleteReconciliation: Bool) -> Void
    ) {
        let dir = directory ?? spillDirectory
        enqueueSpillWork { _ in
            var hadError = false
            do {
                let recon = try Self.withInterprocessSpillLock(in: dir, enabled: true) {
                    Self.reconcileInterruptedDiscardTransactionsLocked(in: dir)
                }
                if recon.hadUnparseableOrDirectoryError || !recon.unresolvedIncidentIDs.isEmpty {
                    hadError = true
                }
            } catch {
                hadError = !Self.isNoSuchFileError(error)
            }
            DispatchQueue.main.async {
                completion(hadError)
            }
        }
    }

    /// Coordinated parent `Discard Draft` cleanup: coordinates with any in-flight spill commit
    /// arbiters across rotated queues so a late writer can never recreate discarded files (`H24-07`),
    /// verifies `expectedExportedInventory` under `.spill.lock` when cleaning up an exported draft (`H26-03`),
    /// journals staging transactions under `.spill.lock` before renaming `.tmp` files (`H26-19`),
    /// captures live/RAM state for stalled-discard recovery (`H24-15`), reconciles late unwound
    /// completion by exact token (`H26-17`), and removes ONLY `incidentID`'s files.
    @discardableResult
    static func discardArchivedMaterials(
        for incidentID: UUID,
        isEvictedCleanup: Bool = false,
        allowClosingEditor: Bool = true,
        expectedUnclaimedDiskInventory: RecoveredSpillDraftSummary? = nil,
        expectedExportedInventory: ExportedMaterialInventory? = nil,
        expectedMaterialEditRevision: UInt64? = nil,
        completion: @escaping (Bool, Error?) -> Void
    ) -> UUID {
        let baselineMaterialRev = currentMaterialEditRevision(for: incidentID)
        // H33-01: Earlier-session discard rows MUST refuse to close or delete any active or
        // archived in-memory editor/state!
        if !allowClosingEditor,
           (retained[incidentID] != nil || preservedStates[incidentID] != nil || spillingEvictedStates[incidentID] != nil) {
            let err = NSError(
                domain: "com.xykong.Markdown.FeedbackMaterialDiscard",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey: "Saved reproduction materials are currently open or claimed.",
                    "inventoryChanged": true,
                ]
            )
            completion(false, err)
            return UUID()
        }
        // H28-02: Refuse automatic evicted-draft cleanup before touching or closing a live editor
        // if materials changed after export!
        if isEvictedCleanup, let expectedMaterialEditRevision, baselineMaterialRev != expectedMaterialEditRevision {
            let err = NSError(
                domain: "com.xykong.Markdown.FeedbackMaterialDiscard",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey: "Reproduction materials changed after export.",
                    "inventoryChanged": true,
                ]
            )
            completion(false, err)
            return UUID()
        }
        // H24-07: Claim discard and collect any in-flight arbiters across rotated queues so
        // discard waits for any irrevocable / in-place write before scanning and deleting!
        let inFlightArbiters = claimDiscardAndCollectInFlightArbiters(for: incidentID)
        let previousProtection = spillProtectionByIncident[incidentID]
        let previousMemoryState = preservedStates[incidentID] ?? spillingEvictedStates[incidentID]
        let previousHadSpillFiles = incidentsWithSpillFiles.contains(incidentID)
        let previousSpillSummary = spillSummaryByIncident[incidentID]
        let previousPendingCleanupDebt = pendingSiblingCleanupDebtByIncident[incidentID]
        // H27-11 & R41 F-11: Register the discard `cleanupToken` BEFORE closing `open.window`
        // and track unclaimed-file cleanup separately from unsaved local content.
        let isUnclaimedDiscard = (expectedUnclaimedDiskInventory != nil)
        let cleanupToken = beginTrackedSpillSave(
            for: incidentID,
            isCleanupOnly: isEvictedCleanup,
            isUnclaimedDiscard: isUnclaimedDiscard
        )
        var capturedLiveEditorState: PreservedMaterialState? = nil
        if let open = retained[incidentID] {
            // H22-34: Capture the latest live open editor edits & resources BEFORE closing, and
            // use `.discardManagedByCoordinator` so `windowWillClose` does NOT launch a competing
            // untracked file removal pass!
            open.commitCurrentEditorText()
            capturedLiveEditorState = open.currentPreservedStateSnapshot()
            // Do NOT bump `materialEditRevision` for the discard operation's own window teardown so
            // an immediate retry after a disk cleanup failure never falsely claims newer user edits (H21-16).
            open.suppressMaterialEditRevisionOnClose = true
            open.pendingCloseDisposition = .discardManagedByCoordinator
            open.pendingCloseAfterBusyOperation = false
            open.pendingCloseWindow = nil
            open.pendingCloseFingerprint = nil
            open.pendingCloseOwnerValidationRevision = nil
            open.hasProtectedUnreadableSpill = false
            open.hasSpillConflict = false
            open.window?.close()
        }
        let baselineStateToRestore = capturedLiveEditorState ?? previousMemoryState
        spillProtectionByIncident.removeValue(forKey: incidentID)
        activeEditorAdoptedSlotVersions.removeValue(forKey: incidentID)
        closedVerifiedBackingByIncident.removeValue(forKey: incidentID)
        if let activeTerm = activeStandaloneTerminationSpillByIncident.removeValue(forKey: incidentID) {
            _ = cancelOrMarkTimedOutSpillCommitArbiter(activeTerm.arbiter)
            finishTrackedSpillSave(activeTerm.token, incidentID: incidentID, durableForLatestRevision: true)
        }
        if let pendingTerm = pendingFollowUpTerminationSpillByIncident.removeValue(forKey: incidentID) {
            finishTrackedSpillSave(pendingTerm.token, incidentID: incidentID, durableForLatestRevision: true)
        }
        preservedStates.removeValue(forKey: incidentID)
        spillingEvictedStates.removeValue(forKey: incidentID)
        preservedOrder.removeAll { $0 == incidentID }
        incidentsWithSpillFiles.remove(incidentID)
        spillSummaryByIncident.removeValue(forKey: incidentID)
        pendingSiblingCleanupDebtByIncident.removeValue(forKey: incidentID)

        let attemptID = UUID()
        let attemptHandle = DiscardAttemptHandle()
        activeDiscardRecoveryByIncident[incidentID] = ActiveDiscardRecoveryContext(
            attemptID: attemptID,
            handle: attemptHandle,
            cleanupToken: cleanupToken,
            baselineState: baselineStateToRestore,
            previousProtection: previousProtection,
            previousHadSpillFiles: previousHadSpillFiles,
            previousSpillSummary: previousSpillSummary,
            baselineMaterialEditRevision: baselineMaterialRev,
            unwound: false
        )

        let dir = spillDirectory
        let maxTotal = maxSpillTotalBytes
        let reader = spillFileReaderForTesting
        let writer = spillFileWriterForTesting
        let remover = spillFileRemoverForTesting
        let enumerator = spillDirectoryEnumeratorForTesting
        let beforeEnumHook = beforeDiscardEnumerationHookForTesting
        let beforeCommitHook = beforeDiscardCommitPointHookForTesting
        let afterCommitHook = afterDiscardCommitPointHookForTesting
        let prodLstat = productionDiscardLstatForTesting
        let prodUnlink = productionDiscardUnlinkForTesting
        let prodRename = productionDiscardRenameForTesting
        let useRealReversibleStaging = (reader == nil && writer == nil && remover == nil && enumerator == nil)
        let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
        let effectiveProductionUnlink = prodUnlink ?? { try FileManager.default.removeItem(at: $0) }
        return enqueueSpillWork { currentWorkerID in
            if attemptHandle.isCancelled {
                DispatchQueue.main.async {
                    if activeDiscardRecoveryByIncident[incidentID]?.attemptID == attemptID {
                        activeDiscardRecoveryByIncident.removeValue(forKey: incidentID)
                    }
                    completion(false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                    finishTrackedSpillSave(cleanupToken, incidentID: incidentID, durableForLatestRevision: false)
                }
                return
            }
            // H24-07: Wait for any in-flight arbiter running on another (e.g. rotated/abandoned)
            // worker queue BEFORE listing and deleting files in `dir` so a late in-place writer
            // can never recreate material AFTER discard reports success!
            for arbiter in inFlightArbiters where arbiter.workerID != currentWorkerID {
                if attemptHandle.isCancelled { break }
                arbiter.waitUntilWorkerFinished()
            }

            var firstError: Error? = nil
            var incompleteRollback = false
            var cancelledBeforeMutation = false
            var mutatedDisk = false
            var inventoryDivergedFilenames: [String] = []
            var recoveredDiskStates: [PreservedMaterialState] = []
            var hadAnyCandidates = false

            // H25-02 test seam: invoke pre-enumeration hook on the old worker queue BEFORE
            // acquiring the interprocess spill lock (simulating a stalled prior task on the old
            // serial queue before discard reaches the lock/directory scan), then re-check
            // cancellation BOTH before AND inside `withInterprocessSpillLock`!
            beforeEnumHook?(incidentID)
            if attemptHandle.isCancelled {
                cancelledBeforeMutation = true
            }

            let workBlock: () -> Void = {
                // H25-02: Re-check cancellation under the spill lock immediately BEFORE enumerating
                // or touching disk so an unwound discard can never delete a replacement saved after recovery!
                if attemptHandle.isCancelled {
                    cancelledBeforeMutation = true
                    return
                }
                if useRealReversibleStaging {
                    // H26-19 & H27-09: Reconcile any prior interrupted discard transactions under
                    // lock first, and NEVER report discard success if staged files for this incident
                    // (or an unreadable journal) could not be restored or removed!
                    let txRecon = Self.reconcileInterruptedDiscardTransactionsLocked(in: dir)
                    if txRecon.unresolvedIncidentIDs.contains(incidentID) || txRecon.hadUnparseableOrDirectoryError {
                        firstError = NSError(
                            domain: "com.xykong.Markdown.FeedbackMaterialDiscard",
                            code: 4,
                            userInfo: [NSLocalizedDescriptionKey: "Could not restore or remove staged reproduction drafts from a previous discard attempt."]
                        )
                        return
                    }
                }
                let candidates: [URL]
                do {
                    candidates = try Self.listIncidentSpillURLsOnWorker(for: incidentID, in: dir, enumerator: enumerator)
                } catch {
                    // H17-15: Real directory listing failure must NEVER be reported as a complete discard
                    // when versioned spill files may remain on disk!
                    firstError = error
                    return
                }

                // H26-03, H33-01 & H-02: Verify EVERY existing disk file under `.spill.lock`
                // against the expected exported inventory OR earlier-session unclaimed inventory
                // requiring complete per-file `lstat` revisions so a missing scan revision can
                // never fall back to filename-only matching and delete a newer replacement!
                let verifyExportedInventoryIfNeeded: ([URL]) -> Bool = { existingURLs in
                    if let expectedUnclaimed = expectedUnclaimedDiskInventory {
                        let actualNames = Set(existingURLs.map(\.lastPathComponent))
                        var metadataMatches = expectedUnclaimed.hasCompleteFileRevisions
                            && (actualNames == expectedUnclaimed.filenames)
                            && (existingURLs.count == expectedUnclaimed.fileCount)
                            && (actualNames == Set(expectedUnclaimed.fileRevisions.keys))
                        if metadataMatches {
                            for fileURL in existingURLs {
                                guard let expectedRev = expectedUnclaimed.fileRevisions[fileURL.lastPathComponent],
                                      let actualRev = PrivateFileWriter.lstatRevision(at: fileURL),
                                      actualRev == expectedRev else {
                                    metadataMatches = false
                                    break
                                }
                            }
                        }
                        if !metadataMatches {
                            inventoryDivergedFilenames = existingURLs.map(\.lastPathComponent).sorted()
                            firstError = NSError(
                                domain: "com.xykong.Markdown.FeedbackMaterialDiscard",
                                code: 3,
                                userInfo: [
                                    NSLocalizedDescriptionKey: "Saved reproduction materials changed on disk.",
                                    "inventoryChanged": true,
                                ]
                            )
                            return false
                        }
                    }
                    guard let expected = expectedExportedInventory else { return true }
                    let expectedByName = Dictionary(
                        expected.diskEntries.map { ($0.filename, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    var diverged: [String] = []
                    for fileURL in existingURLs {
                        let name = fileURL.lastPathComponent
                        guard let expEntry = expectedByName[name] else {
                            diverged.append(name)
                            continue
                        }
                        let identity = RetirableSpillIdentity(
                            stateVersion: expEntry.stateVersion,
                            fileRevision: expEntry.fileRevision
                        )
                        let status = Self.verifyRetirableSpillFile(
                            at: fileURL,
                            expected: identity,
                            maxTotalBytes: maxTotal,
                            reader: reader
                        )
                        if status != .matches {
                            diverged.append(name)
                        }
                    }
                    if !diverged.isEmpty {
                        inventoryDivergedFilenames = existingURLs.map(\.lastPathComponent).sorted()
                        firstError = NSError(
                            domain: "com.xykong.Markdown.FeedbackMaterialDiscard",
                            code: 3,
                            userInfo: [
                                NSLocalizedDescriptionKey: "Reproduction materials changed on disk after export.",
                                "inventoryChanged": true,
                            ]
                        )
                        return false
                    }
                    return true
                }

                if useRealReversibleStaging {
                    // H25-06: Distinguish confirmed absence (`ENOENT`) from real `lstat` I/O errors
                    // and fail BEFORE staging or deleting anything so a draft is never skipped silently!
                    var existingURLs: [URL] = []
                    for fileURL in candidates {
                        if attemptHandle.isCancelled {
                            cancelledBeforeMutation = true
                            return
                        }
                        let lstatErrno: Int32
                        if let prodLstat {
                            lstatErrno = prodLstat(fileURL)
                        } else {
                            var st = stat()
                            lstatErrno = fileURL.withUnsafeFileSystemRepresentation { p -> Int32 in
                                guard let p else { return EINVAL }
                                return Darwin.lstat(p, &st) == 0 ? 0 : errno
                            }
                        }
                        if lstatErrno == 0 {
                            existingURLs.append(fileURL)
                        } else if lstatErrno == ENOENT {
                            continue
                        } else {
                            firstError = NSError(domain: NSPOSIXErrorDomain, code: Int(lstatErrno))
                            return
                        }
                    }
                    hadAnyCandidates = !existingURLs.isEmpty
                    guard verifyExportedInventoryIfNeeded(existingURLs) else { return }
                    guard !existingURLs.isEmpty else { return }

                    // R59 H-F12: Pre-size worst-case discard transaction JSON (including all
                    // rollback filenames) against `maxDiscardTransactionBytes` BEFORE moving any
                    // file, splitting large inventories into deterministic recoverable batches.
                    guard let discardBatches = Self.partitionDiscardURLsIntoTransactionBatches(
                        existingURLs,
                        incidentID: incidentID,
                        maxBytes: Self.maxDiscardTransactionBytes
                    ) else {
                        firstError = CocoaError(.fileWriteUnknown)
                        return
                    }

                    for batchURLs in discardBatches {
                    if attemptHandle.isCancelled {
                        if !mutatedDisk { cancelledBeforeMutation = true }
                        return
                    }
                    // H26-19: Journal the planned staging transaction under `.spill.lock` BEFORE
                    // renaming any file so a crash or forced quit either restores uncommitted
                    // drafts or completes committed unlinks on restart!
                    let txID = UUID().uuidString
                    let txURL = dir.appendingPathComponent("\(Self.discardTransactionPrefix)\(txID).json")
                    let plannedPairs: [(original: URL, staged: URL)] = batchURLs.map { orig in
                        (orig, dir.appendingPathComponent("\(Self.discardStagePrefix)\(UUID().uuidString).tmp"))
                    }
                    var transaction = DiscardStagingTransaction(
                        version: 1,
                        transactionID: txID,
                        incidentID: incidentID.uuidString,
                        ownerPID: getpid(),
                        committed: false,
                        entries: plannedPairs.map {
                            DiscardStagingTransaction.Entry(
                                originalFilename: $0.original.lastPathComponent,
                                stagedFilename: $0.staged.lastPathComponent
                            )
                        }
                    )
                    Self.discardTxLock.withLock { _ = Self.activeDiscardTransactionIDs.insert(txID) }
                    defer { Self.discardTxLock.withLock { _ = Self.activeDiscardTransactionIDs.remove(txID) } }
                    do {
                        let txData = try JSONEncoder().encode(transaction)
                        try PrivateFileWriter.writeAtomic(txData, to: txURL)
                    } catch {
                        firstError = error
                        return
                    }

                    // H24-08 & H25-05: Reversible atomic staging on the real filesystem — stage-rename
                    // ALL existing files first, capture byte-for-byte rollback copies before unlinking
                    // when multiple files exist so a mid-sequence unlink error restores EVERY earlier
                    // version byte-for-byte, and place at most one unreadable/opaque file last so it
                    // rolls back via atomic `rename` without needing a read!
                    var stagedPairs: [(original: URL, staged: URL)] = []
                    for pair in plannedPairs {
                        if attemptHandle.isCancelled {
                            cancelledBeforeMutation = true
                            break
                        }
                        let rc = Self.performProductionDiscardRename(from: pair.original, to: pair.staged, exclusive: false, hook: prodRename)
                        if rc == 0 {
                            mutatedDisk = true
                            stagedPairs.append(pair)
                        } else if errno != ENOENT {
                            firstError = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                            break
                        }
                    }
                    let rollbackStagedPairs: ([(original: URL, staged: URL)]) -> Void = { pairs in
                        for pair in pairs.reversed() {
                            let rc = Self.performProductionDiscardRename(from: pair.staged, to: pair.original, exclusive: false, hook: prodRename)
                            if rc != 0 { incompleteRollback = true }
                        }
                        if !incompleteRollback {
                            try? FileManager.default.removeItem(at: txURL)
                        }
                    }
                    if cancelledBeforeMutation || firstError != nil {
                        rollbackStagedPairs(stagedPairs)
                        return
                    }

                    struct StagedUnlinkEntry {
                        let original: URL
                        let staged: URL
                        let rollback: URL?
                        let rawData: Data?
                        let decoded: PreservedMaterialState?
                        let deferUnlinkUntilAfterCommit: Bool
                    }
                    var orderedUnlinkEntries: [StagedUnlinkEntry] = []
                    var createdRollbackURLs: [URL] = []
                    let cleanupCreatedRollbacks: () -> Void = {
                        for rbURL in createdRollbackURLs {
                            try? FileManager.default.removeItem(at: rbURL)
                        }
                        createdRollbackURLs.removeAll()
                    }
                    // H28-07, H29-09 & H33-05: Keep a recoverable filesystem entry for EVERY
                    // original file (including a single disk-only file and a sole unreadable file!)
                    // until the durable `committed = true` journal write succeeds:
                    // - Every readable staged file gets a pre-journaled `.bak` rollback copy BEFORE
                    //   its staged file is unlinked, so a commit-write failure rolls back byte-for-byte.
                    // - A sole unreadable file (which cannot be backed up via read) stays at its
                    //   staged `.tmp` path until AFTER `committed = true` is durable, so a commit-write
                    //   failure restores it intact via atomic `rename`.
                    var readableEntries: [StagedUnlinkEntry] = []
                    var unreadableEntries: [(pair: (original: URL, staged: URL), error: Error)] = []
                    for pair in stagedPairs {
                        if attemptHandle.isCancelled {
                            cancelledBeforeMutation = true
                            cleanupCreatedRollbacks()
                            rollbackStagedPairs(stagedPairs)
                            return
                        }
                        do {
                            let raw = try BoundedFileReader.read(pair.staged, maxBytes: maxTotal, rejectSymlink: true)
                            let decoded = try? JSONDecoder().decode(PreservedMaterialState.self, from: raw)
                            readableEntries.append(StagedUnlinkEntry(
                                original: pair.original,
                                staged: pair.staged,
                                rollback: nil,
                                rawData: raw,
                                decoded: decoded,
                                deferUnlinkUntilAfterCommit: false
                            ))
                        } catch {
                            unreadableEntries.append((pair, error))
                        }
                    }
                    if unreadableEntries.count > 1 {
                        firstError = unreadableEntries[0].error
                        rollbackStagedPairs(stagedPairs)
                        return
                    }
                    let plannedReadableEntries: [StagedUnlinkEntry] = readableEntries.map { item in
                        let rbURL = dir.appendingPathComponent("\(Self.discardRollbackPrefix)\(UUID().uuidString).bak")
                        return StagedUnlinkEntry(
                            original: item.original,
                            staged: item.staged,
                            rollback: rbURL,
                            rawData: item.rawData,
                            decoded: item.decoded,
                            deferUnlinkUntilAfterCommit: false
                        )
                    }
                    orderedUnlinkEntries = plannedReadableEntries
                    if let soleUnreadable = unreadableEntries.first {
                        orderedUnlinkEntries.append(StagedUnlinkEntry(
                            original: soleUnreadable.pair.original,
                            staged: soleUnreadable.pair.staged,
                            rollback: nil,
                            rawData: nil,
                            decoded: nil,
                            deferUnlinkUntilAfterCommit: true
                        ))
                    }
                    if !plannedReadableEntries.isEmpty {
                        transaction.entries = orderedUnlinkEntries.map {
                            DiscardStagingTransaction.Entry(
                                originalFilename: $0.original.lastPathComponent,
                                stagedFilename: $0.staged.lastPathComponent,
                                rollbackFilename: $0.rollback?.lastPathComponent
                            )
                        }
                        do {
                            let updatedTxData = try JSONEncoder().encode(transaction)
                            try Self.writeDiscardTransaction(updatedTxData, to: txURL, committed: false)
                        } catch {
                            firstError = error
                            rollbackStagedPairs(stagedPairs)
                            return
                        }
                        for (rbIdx, item) in plannedReadableEntries.enumerated() {
                            if attemptHandle.isCancelled {
                                cancelledBeforeMutation = true
                                cleanupCreatedRollbacks()
                                rollbackStagedPairs(stagedPairs)
                                return
                            }
                            guard let rbURL = item.rollback else { continue }
                            do {
                                try PrivateFileWriter.writeAtomic(item.rawData ?? Data(), to: rbURL)
                                createdRollbackURLs.append(rbURL)
                                if rbIdx == 0 {
                                    try Self.afterFirstDiscardRollbackWriteForTesting?(rbURL)
                                }
                            } catch {
                                firstError = error
                                cleanupCreatedRollbacks()
                                rollbackStagedPairs(stagedPairs)
                                return
                            }
                        }
                    }

                    beforeCommitHook?(incidentID)
                    if attemptHandle.isCancelled {
                        cancelledBeforeMutation = true
                        cleanupCreatedRollbacks()
                        rollbackStagedPairs(orderedUnlinkEntries.map { ($0.original, $0.staged) })
                        return
                    }

                    // H27-03, H28-07 & H33-05: Unlink ONLY entries backed by a durable `.bak` copy
                    // before commit; leave any `deferUnlinkUntilAfterCommit` unreadable file intact
                    // at its staged `.tmp` path until `committed = true` is durable on disk!
                    var unlinkedEntries: [StagedUnlinkEntry] = []
                    var deferredPostCommitUnlinks: [StagedUnlinkEntry] = []
                    for (idx, entry) in orderedUnlinkEntries.enumerated() {
                        if entry.deferUnlinkUntilAfterCommit {
                            deferredPostCommitUnlinks.append(entry)
                            continue
                        }
                        if unlinkedEntries.isEmpty && attemptHandle.isCancelled {
                            cancelledBeforeMutation = true
                            cleanupCreatedRollbacks()
                            rollbackStagedPairs(orderedUnlinkEntries.map { ($0.original, $0.staged) })
                            return
                        }
                        do {
                            try effectiveProductionUnlink(entry.staged)
                            unlinkedEntries.append(entry)
                        } catch {
                            if !isNoSuchFileError(error) {
                                firstError = error
                                // 1. Restore remaining un-unlinked staged files via atomic rename,
                                //    removing their unused rollback copies once restored.
                                for remaining in orderedUnlinkEntries[idx...].reversed() {
                                    let rc = Self.performProductionDiscardRename(
                                        from: remaining.staged,
                                        to: remaining.original,
                                        exclusive: false,
                                        hook: prodRename
                                    )
                                    if rc != 0 {
                                        incompleteRollback = true
                                    } else if let rbURL = remaining.rollback {
                                        try? FileManager.default.removeItem(at: rbURL)
                                    }
                                }
                                // 2. Restore EVERY earlier unlinked file byte-for-byte from its durable
                                //    rollback copy (or in-memory backup) (`H25-05`, `H28-07`)!
                                for removed in unlinkedEntries.reversed() {
                                    if let decoded = removed.decoded {
                                        recoveredDiskStates.append(decoded)
                                    }
                                    var restoredRemoved = false
                                    if let rbURL = removed.rollback {
                                        let rbRC = Self.performProductionDiscardRename(
                                            from: rbURL,
                                            to: removed.original,
                                            exclusive: false,
                                            hook: prodRename
                                        )
                                        if rbRC == 0 {
                                            restoredRemoved = true
                                        }
                                    }
                                    if !restoredRemoved {
                                        if let rawData = removed.rawData {
                                            do {
                                                try PrivateFileWriter.writeAtomic(rawData, to: removed.original)
                                                if let rbURL = removed.rollback {
                                                    try? FileManager.default.removeItem(at: rbURL)
                                                }
                                            } catch {
                                                incompleteRollback = true
                                            }
                                        } else {
                                            incompleteRollback = true
                                        }
                                    }
                                }
                                if !incompleteRollback {
                                    try? FileManager.default.removeItem(at: txURL)
                                }
                                break
                            }
                        }
                    }
                    if firstError == nil && !cancelledBeforeMutation {
                        // H26-19, H27-03, H28-07, H29-06 & H33-05: Writing `committed = true` is a
                        // CHECKED transaction step. Only remove rollback files and unlink deferred
                        // unreadable staged entries AFTER the committed marker is durable on disk!
                        transaction.committed = true
                        transaction.entries = orderedUnlinkEntries.map {
                            DiscardStagingTransaction.Entry(
                                originalFilename: $0.original.lastPathComponent,
                                stagedFilename: $0.staged.lastPathComponent,
                                rollbackFilename: $0.rollback?.lastPathComponent
                            )
                        }
                        do {
                            let committedData = try JSONEncoder().encode(transaction)
                            try Self.writeDiscardTransaction(committedData, to: txURL, committed: true)
                        } catch {
                            // Commit write failed while EVERY entry still has either its staged
                            // `.tmp` file (for deferred unreadable entries) or its durable `.bak`
                            // rollback copy: restore ALL originals and report failure!
                            firstError = error
                            for deferred in deferredPostCommitUnlinks.reversed() {
                                let rc = Self.performProductionDiscardRename(
                                    from: deferred.staged,
                                    to: deferred.original,
                                    exclusive: false,
                                    hook: prodRename
                                )
                                if rc != 0 {
                                    incompleteRollback = true
                                }
                            }
                            for removed in unlinkedEntries.reversed() {
                                if let decoded = removed.decoded {
                                    recoveredDiskStates.append(decoded)
                                }
                                var restoredRemoved = false
                                if let rbURL = removed.rollback {
                                    let rbRC = Self.performProductionDiscardRename(
                                        from: rbURL,
                                        to: removed.original,
                                        exclusive: false,
                                        hook: prodRename
                                    )
                                    if rbRC == 0 {
                                        restoredRemoved = true
                                    }
                                }
                                if !restoredRemoved {
                                    if let rawData = removed.rawData {
                                        do {
                                            try PrivateFileWriter.writeAtomic(rawData, to: removed.original)
                                            if let rbURL = removed.rollback {
                                                try? FileManager.default.removeItem(at: rbURL)
                                            }
                                        } catch {
                                            incompleteRollback = true
                                        }
                                    } else {
                                        incompleteRollback = true
                                    }
                                }
                            }
                            if !incompleteRollback {
                                try? FileManager.default.removeItem(at: txURL)
                            }
                            return
                        }
                        afterCommitHook?(incidentID)
                        var allPostCommitCleanupDone = true
                        for deferred in deferredPostCommitUnlinks {
                            do {
                                try effectiveProductionUnlink(deferred.staged)
                            } catch {
                                if !isNoSuchFileError(error) {
                                    allPostCommitCleanupDone = false
                                }
                            }
                        }
                        for rbURL in createdRollbackURLs {
                            do {
                                try Self.removeDiscardRollbackFile(at: rbURL)
                            } catch {
                                if !isNoSuchFileError(error) {
                                    allPostCommitCleanupDone = false
                                }
                            }
                        }
                        if allPostCommitCleanupDone {
                            try? FileManager.default.removeItem(at: txURL)
                        }
                    } else {
                        return
                    }
                    } // end for batchURLs in discardBatches
                    return
                }

                // Hooked / custom I/O path (`H24-08`): capture exact RAW rollback bytes BEFORE
                // deleting any file. Abort BEFORE deleting ANY file if a rollback copy cannot be
                // secured for an existing candidate when multiple files exist!
                var existingURLs: [URL] = []
                for fileURL in candidates {
                    if attemptHandle.isCancelled {
                        cancelledBeforeMutation = true
                        return
                    }
                    var st = stat()
                    let statOK = fileURL.withUnsafeFileSystemRepresentation { p -> Bool in
                        guard let p else { return false }
                        return Darwin.lstat(p, &st) == 0
                    }
                    if statOK || (enumerator != nil && {
                        if let listed = try? enumerator!(dir) {
                            return listed.contains(where: { $0.url.lastPathComponent == fileURL.lastPathComponent })
                        }
                        return false
                    }()) {
                        existingURLs.append(fileURL)
                    } else if reader != nil {
                        // Support pure in-memory reader hooks without real files on disk.
                        if (try? reader!(fileURL)) != nil {
                            existingURLs.append(fileURL)
                        }
                    }
                }
                hadAnyCandidates = !existingURLs.isEmpty
                guard verifyExportedInventoryIfNeeded(existingURLs) else { return }

                struct PreloadedEntry {
                    let url: URL
                    let rawData: Data?
                    let decoded: PreservedMaterialState?
                }
                var preloaded: [PreloadedEntry] = []
                for fileURL in existingURLs {
                    if attemptHandle.isCancelled {
                        cancelledBeforeMutation = true
                        return
                    }
                    do {
                        let raw: Data
                        if let reader {
                            raw = try reader(fileURL)
                        } else {
                            raw = try BoundedFileReader.read(fileURL, maxBytes: maxTotal, rejectSymlink: true)
                        }
                        let decoded = try? JSONDecoder().decode(PreservedMaterialState.self, from: raw)
                        preloaded.append(PreloadedEntry(url: fileURL, rawData: raw, decoded: decoded))
                    } catch {
                        if isNoSuchFileError(error) {
                            continue
                        }
                        // H24-08: When multiple files exist and a rollback copy cannot be captured
                        // for ANY candidate (e.g., temporary read error on file A), abort BEFORE
                        // deleting ANY file so A survives byte-for-byte alongside B!
                        if existingURLs.count > 1 {
                            firstError = error
                            return
                        }
                        preloaded.append(PreloadedEntry(url: fileURL, rawData: nil, decoded: nil))
                    }
                }

                var removedEntries: [PreloadedEntry] = []
                for entry in preloaded {
                    if removedEntries.isEmpty && attemptHandle.isCancelled {
                        cancelledBeforeMutation = true
                        return
                    }
                    do {
                        try effectiveRemover(entry.url)
                        mutatedDisk = true
                        removedEntries.append(entry)
                    } catch {
                        if !isNoSuchFileError(error) {
                            firstError = error
                            // H24-08: Stop deleting immediately on first failure!
                            break
                        }
                    }
                }
                if firstError != nil {
                    // Restore exact original raw bytes for every already-removed entry!
                    for removed in removedEntries.reversed() {
                        if let decoded = removed.decoded {
                            recoveredDiskStates.append(decoded)
                        }
                        if let rawData = removed.rawData {
                            do {
                                if let writer {
                                    try writer(rawData, removed.url)
                                } else {
                                    try PrivateFileWriter.writeAtomic(rawData, to: removed.url)
                                }
                            } catch {
                                incompleteRollback = true
                            }
                        } else {
                            incompleteRollback = true
                        }
                    }
                }
            }

            do {
                try Self.withInterprocessSpillLock(in: dir, enabled: useRealReversibleStaging) {
                    workBlock()
                }
            } catch {
                if firstError == nil && !cancelledBeforeMutation { firstError = error }
            }

            let finalError: Error? = {
                if cancelledBeforeMutation {
                    return NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
                }
                guard let err = firstError else { return nil }
                if incompleteRollback {
                    return NSError(
                        domain: "com.xykong.Markdown.FeedbackMaterialDiscard",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Discard failed and rollback could not restore all original files.",
                            NSUnderlyingErrorKey: err,
                            "incompleteRollback": true
                        ]
                    )
                }
                return err
            }()

            DispatchQueue.main.async {
                let recoveryCtx = activeDiscardRecoveryByIncident[incidentID]
                let wasUnwound = attemptHandle.isCancelled || (recoveryCtx?.attemptID == attemptID && recoveryCtx?.unwound == true)
                if recoveryCtx?.attemptID == attemptID {
                    activeDiscardRecoveryByIncident.removeValue(forKey: incidentID)
                }
                if cancelledBeforeMutation {
                    // H25-02 & R45 Host F-10: Install the attempt failure marker BEFORE invoking
                    // completion so the UI captures this exact attempt's cleanup token.
                    finishTrackedSpillSave(cleanupToken, incidentID: incidentID, durableForLatestRevision: false)
                    completion(false, finalError)
                    return
                }
                if let finalError {
                    if !wasUnwound {
                        if previousHadSpillFiles || previousProtection != nil || hadAnyCandidates || !inventoryDivergedFilenames.isEmpty {
                            incidentsWithSpillFiles.insert(incidentID)
                        }
                        if let previousSpillSummary {
                            spillSummaryByIncident[incidentID] = previousSpillSummary
                        }
                        if !inventoryDivergedFilenames.isEmpty {
                            var rec = previousProtection ?? SpillProtectionRecord()
                            rec.protectedFilenames.formUnion(inventoryDivergedFilenames)
                            spillProtectionByIncident[incidentID] = rec
                        } else if let previousProtection {
                            spillProtectionByIncident[incidentID] = previousProtection
                        }
                        if let previousPendingCleanupDebt {
                            pendingSiblingCleanupDebtByIncident[incidentID] = previousPendingCleanupDebt
                        }
                    }
                    // Restore live editor state merged with any pre-existing versions whose disk
                    // files were removed before the partial cleanup failure (H22-34).
                    var restoredState = baselineStateToRestore
                    for recovered in recoveredDiskStates {
                        if var base = restoredState {
                            var allSnaps = base.allDistinctSnapshots()
                            for snap in recovered.allDistinctSnapshots() {
                                if !allSnaps.contains(where: { $0.matchesRecoveryIdentity(of: snap) }) {
                                    allSnaps.append(snap)
                                }
                            }
                            let extras = Array(allSnaps.dropFirst())
                            base.alternateSnapshot = extras.first
                            base.additionalAlternates = Array(extras.dropFirst())
                            restoredState = base
                        } else {
                            restoredState = recovered
                        }
                    }
                    if let restoredState, preservedStates[incidentID] == nil {
                        preservedStates[incidentID] = restoredState
                        preservedOrder.removeAll { $0 == incidentID }
                        preservedOrder.append(incidentID)
                    }
                    let isPreMutationInventoryMismatch = isUnclaimedDiscard
                        && !mutatedDisk
                        && !incompleteRollback
                        && (((finalError as NSError?)?.userInfo["inventoryChanged"] as? Bool) == true)
                    // R45 Host F-10: Install this attempt's failure marker BEFORE invoking completion
                    // so the UI callback reads the current attempt token (never the previous one).
                    finishTrackedSpillSave(
                        cleanupToken,
                        incidentID: incidentID,
                        durableForLatestRevision: false,
                        preMutationInventoryMismatch: isPreMutationInventoryMismatch
                    )
                    completion(false, finalError)
                } else {
                    if wasUnwound {
                        // H24-15, H25-02 & H26-17: Discard already unwound on timeout/quit-cancel.
                        // Never wipe newer edits or replacement files created after thawing, AND
                        // reconcile late success against the exact attempt token so its stale quit
                        // marker clears while any newer independent failure survives!
                        let hasNewerActiveTokenForIncident = activeSpillSaveTokens.values.contains { $0.incidentID == incidentID }
                        if currentMaterialEditRevision(for: incidentID) == baselineMaterialRev,
                           retained[incidentID] == nil,
                           !hasNewerActiveTokenForIncident {
                            preservedStates.removeValue(forKey: incidentID)
                            preservedOrder.removeAll { $0 == incidentID }
                            incidentsWithSpillFiles.remove(incidentID)
                            durableClosedStateVersionByIncident.removeValue(forKey: incidentID)
                            spillSummaryByIncident.removeValue(forKey: incidentID)
                            spillProtectionByIncident.removeValue(forKey: incidentID)
                            if isUnclaimedDiscard {
                                if unresolvedUnclaimedDiscardByIncident[incidentID]?.marker.token == cleanupToken {
                                    unresolvedUnclaimedDiscardByIncident.removeValue(forKey: incidentID)
                                }
                            } else if isEvictedCleanup {
                                if unresolvedCleanupFailuresByIncident[incidentID]?.token == cleanupToken {
                                    unresolvedCleanupFailuresByIncident.removeValue(forKey: incidentID)
                                }
                            } else {
                                if unresolvedFailedSpillByIncident[incidentID]?.token == cleanupToken {
                                    unresolvedFailedSpillByIncident.removeValue(forKey: incidentID)
                                }
                            }
                        }
                    } else {
                        bumpMaterialEditRevision(for: incidentID)
                        durableClosedStateVersionByIncident.removeValue(forKey: incidentID)
                        unresolvedFailedSpillByIncident.removeValue(forKey: incidentID)
                        unresolvedCleanupFailuresByIncident.removeValue(forKey: incidentID)
                        unresolvedUnclaimedDiscardByIncident.removeValue(forKey: incidentID)
                        pendingSiblingCleanupDebtByIncident.removeValue(forKey: incidentID)
                    }
                    completion(true, nil)
                    finishTrackedSpillSave(cleanupToken, incidentID: incidentID, durableForLatestRevision: true)
                }
            }
        }
    }

    private static var spillDirectory: URL {
        if let testDir = spillDirectoryForTesting {
            return testDir
        }
        if FeedbackPanelStyle.isRunningUnderXCTest {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("flux-material-spill-xctest-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        return SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("FeedbackMaterialSpill", isDirectory: true)
    }

    private static func primarySpillFilename(for id: UUID) -> String { "\(id.uuidString).json" }
    private static var lastSpillFilenameMicros: UInt64 = 0
    private static var nextSpillFilenameSeq: UInt64 = 0
    private static func secondarySpillFilename(for id: UUID) -> String { "\(id.uuidString).new-draft.json" }
    private static func versionedSpillFilename(for id: UUID) -> String {
        spillCommitLock.lock()
        let nowMicros = UInt64(max(0, Date().timeIntervalSince1970 * 1_000_000.0))
        if nowMicros >= lastSpillFilenameMicros {
            lastSpillFilenameMicros = nowMicros
        }
        nextSpillFilenameSeq &+= 1
        let micros = lastSpillFilenameMicros
        let seq = nextSpillFilenameSeq
        spillCommitLock.unlock()
        return String(format: "%@.draft-%016llx-%08llx-%@.json", id.uuidString, micros, seq, UUID().uuidString)
    }

    /// Lightweight summary of an unclaimed persisted material spill on disk discovered across
    /// relaunches so unsent general drafts saved on quit remain restorable and discardable (H30-01, H33-01).
    struct RecoveredSpillDraftSummary: Identifiable, Equatable {
        var id: UUID { incidentID }
        let incidentID: UUID
        let fileCount: Int
        let totalBytes: Int
        let latestModifiedAt: Date
        let filenames: Set<String>
        let fileRevisions: [String: BoundedFileReader.FileRevisionSnapshot]
        /// True ONLY when every scanned filename has a captured `FileRevisionSnapshot` (`lstat`) (H-02).
        var hasCompleteFileRevisions: Bool {
            !filenames.isEmpty
                && fileRevisions.count == filenames.count
                && Set(fileRevisions.keys) == filenames
        }

        init(
            incidentID: UUID,
            fileCount: Int,
            totalBytes: Int,
            latestModifiedAt: Date,
            filenames: Set<String> = [],
            fileRevisions: [String: BoundedFileReader.FileRevisionSnapshot] = [:]
        ) {
            self.incidentID = incidentID
            self.fileCount = fileCount
            self.totalBytes = totalBytes
            self.latestModifiedAt = latestModifiedAt
            self.filenames = filenames
            self.fileRevisions = fileRevisions
        }
    }

    /// Typed scan result distinguishing an absent spill directory, a complete listing, and a
    /// partial or failed listing so transient I/O errors never wipe visible recovery rows (H33-15).
    struct RecoveredSpillScanResult {
        enum Status: Equatable {
            case absent
            case complete
            case partialOrFailed
        }
        let status: Status
        let summaries: [RecoveredSpillDraftSummary]
        let error: Error?
    }

    static var activeWindowIncidentIDs: Set<UUID> {
        Set(retained.filter { !$0.value.isClosed }.keys)
    }

    static var preservedStateIncidentIDs: Set<UUID> {
        Set(preservedStates.keys)
            .union(spillingEvictedStates.keys)
            .union(closedVerifiedBackingByIncident.keys)
    }

    /// Parses the leading incident UUID from a recognized material spill filename
    /// (`<UUID>.json`, `<UUID>.new-draft.json`, or `<UUID>.draft-*.json`).
    private static func extractIncidentID(fromSpillFilename filename: String) -> UUID? {
        guard filename.hasSuffix(".json"), !filename.hasPrefix(".") else { return nil }
        guard filename.count >= 41 else { return nil } // 36 UUID + ".json"
        let prefix = String(filename.prefix(36))
        guard let uuid = UUID(uuidString: prefix) else { return nil }
        guard isSpillFilename(filename, for: uuid) else { return nil }
        return uuid
    }

    /// Scans the material spill directory off-main for persisted drafts not claimed by any active
    /// draft, archived draft, failed-save row, or open materials editor (H30-01).
    static func scanUnclaimedSpillDraftsAsync(
        excluding excludedIDs: Set<UUID>,
        in directory: URL? = nil,
        completion: @escaping ([RecoveredSpillDraftSummary]) -> Void
    ) {
        scanUnclaimedSpillDraftsDetailedAsync(excluding: excludedIDs, in: directory) { result in
            completion(result.summaries)
        }
    }

    /// Detailed typed scan reporting absent directory vs complete listing vs partial/failed scan
    /// (including individual metadata lookup failures or unresolved discard transactions; H33-15).
    static func scanUnclaimedSpillDraftsDetailedAsync(
        excluding excludedIDs: Set<UUID>,
        in directory: URL? = nil,
        completion: @escaping (RecoveredSpillScanResult) -> Void
    ) {
        let dir = directory ?? spillDirectory
        let enumerator = spillDirectoryEnumeratorForTesting
        enqueueSpillWork { _ in
            var grouped: [UUID: (count: Int, bytes: Int, mtime: Date, names: Set<String>, revisions: [String: BoundedFileReader.FileRevisionSnapshot])] = [:]
            var scanStatus: RecoveredSpillScanResult.Status = .complete
            var scanError: Error? = nil

            if let enumerator {
                do {
                    let listed = try enumerator(dir)
                    for item in listed {
                        let name = item.url.lastPathComponent
                        if name.hasPrefix(Self.discardTransactionPrefix) || name.hasPrefix(Self.discardStagePrefix) {
                            scanStatus = .partialOrFailed
                            if scanError == nil {
                                scanError = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                            }
                            continue
                        }
                        guard let id = Self.extractIncidentID(fromSpillFilename: name),
                              !excludedIDs.contains(id) else { continue }
                        var existing = grouped[id] ?? (0, 0, .distantPast, [], [:])
                        existing.count += 1
                        existing.bytes += max(0, item.size)
                        existing.mtime = max(existing.mtime, item.mtime)
                        existing.names.insert(name)
                        if let rev = PrivateFileWriter.lstatRevision(at: item.url) {
                            existing.revisions[name] = rev
                        } else {
                            // H-02: Require a valid `lstat` revision for EVERY scanned spill file;
                            // missing revisions mark the scan incomplete and block destructive Discard.
                            scanStatus = .partialOrFailed
                            if scanError == nil {
                                scanError = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                            }
                        }
                        grouped[id] = existing
                    }
                } catch {
                    if Self.isNoSuchFileError(error) {
                        scanStatus = .absent
                    } else {
                        scanStatus = .partialOrFailed
                        scanError = error
                    }
                }
            } else {
                do {
                    let listed = try FileManager.default.contentsOfDirectory(
                        at: dir,
                        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
                    )
                    for url in listed {
                        let name = url.lastPathComponent
                        if name.hasPrefix(Self.discardTransactionPrefix) || name.hasPrefix(Self.discardStagePrefix) {
                            scanStatus = .partialOrFailed
                            if scanError == nil {
                                scanError = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                            }
                            continue
                        }
                        guard let id = Self.extractIncidentID(fromSpillFilename: name),
                              !excludedIDs.contains(id) else { continue }
                        do {
                            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                            let size = max(0, values.fileSize ?? 0)
                            let mtime = values.contentModificationDate ?? .distantPast
                            var existing = grouped[id] ?? (0, 0, .distantPast, [], [:])
                            existing.count += 1
                            existing.bytes += size
                            existing.mtime = max(existing.mtime, mtime)
                            existing.names.insert(name)
                            if let rev = PrivateFileWriter.lstatRevision(at: url) {
                                existing.revisions[name] = rev
                            } else {
                                // H-02: Missing `lstat` revision marks scan incomplete and blocks Discard.
                                scanStatus = .partialOrFailed
                                if scanError == nil {
                                    scanError = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                                }
                            }
                            grouped[id] = existing
                        } catch {
                            if !Self.isNoSuchFileError(error) {
                                scanStatus = .partialOrFailed
                                if scanError == nil { scanError = error }
                            }
                        }
                    }
                } catch {
                    if Self.isNoSuchFileError(error) {
                        scanStatus = .absent
                    } else {
                        scanStatus = .partialOrFailed
                        scanError = error
                    }
                }
            }
            let summaries = grouped.map { id, info in
                RecoveredSpillDraftSummary(
                    incidentID: id,
                    fileCount: info.count,
                    totalBytes: info.bytes,
                    latestModifiedAt: info.mtime,
                    filenames: info.names,
                    fileRevisions: info.revisions
                )
            }.sorted { lhs, rhs in
                if lhs.latestModifiedAt != rhs.latestModifiedAt {
                    return lhs.latestModifiedAt > rhs.latestModifiedAt
                }
                return lhs.incidentID.uuidString < rhs.incidentID.uuidString
            }
            let result = RecoveredSpillScanResult(
                status: scanStatus,
                summaries: summaries,
                error: scanError
            )
            DispatchQueue.main.async {
                for s in summaries {
                    Self.incidentsWithSpillFiles.insert(s.incidentID)
                }
                completion(result)
            }
        }
    }

    private static func isSpillFilename(_ filename: String, for id: UUID) -> Bool {
        let prefix = id.uuidString
        return filename == "\(prefix).json"
            || filename == "\(prefix).new-draft.json"
            || (filename.hasPrefix("\(prefix).draft-") && filename.hasSuffix(".json"))
    }

    private static func isNoSuchFileError(_ error: Error) -> Bool {
        let ns = error as NSError
        return (ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError)
            || (ns.domain == NSCocoaErrorDomain && ns.code == NSFileNoSuchFileError)
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
    }

    /// Throwing spill directory enumerator treating ONLY an absent directory (`ENOENT`) as empty
    /// and propagating real permission/I/O errors so callers never miss versioned files (H17-15).
    private static func listIncidentSpillURLsOnWorker(
        for id: UUID,
        in dir: URL,
        enumerator: ((URL) throws -> [(url: URL, mtime: Date, size: Int)])?
    ) throws -> [URL] {
        var found: [URL] = []
        var seenNames = Set<String>()
        if let enumerator {
            do {
                let listed = try enumerator(dir)
                for item in listed where isSpillFilename(item.url.lastPathComponent, for: id) {
                    if seenNames.insert(item.url.lastPathComponent).inserted {
                        found.append(item.url)
                    }
                }
            } catch {
                if !isNoSuchFileError(error) {
                    throw error
                }
            }
        } else {
            do {
                let listed = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                for url in listed where isSpillFilename(url.lastPathComponent, for: id) {
                    if seenNames.insert(url.lastPathComponent).inserted {
                        found.append(dir.appendingPathComponent(url.lastPathComponent))
                    }
                }
            } catch {
                if !isNoSuchFileError(error) {
                    throw error
                }
            }
        }
        // Always include primary and secondary paths so custom reader hooks without directory
        // listing still probe both canonical slots cleanly.
        for defaultName in [primarySpillFilename(for: id), secondarySpillFilename(for: id)] {
            if seenNames.insert(defaultName).inserted {
                found.append(dir.appendingPathComponent(defaultName))
            }
        }
        return found.sorted { lhs, rhs in
            let lName = lhs.lastPathComponent
            let rName = rhs.lastPathComponent
            if lName == primarySpillFilename(for: id) { return true }
            if rName == primarySpillFilename(for: id) { return false }
            if lName == secondarySpillFilename(for: id) { return true }
            if rName == secondarySpillFilename(for: id) { return false }
            return lName < rName
        }
    }

    private static func incidentSpillURLsOnWorker(
        for id: UUID,
        in dir: URL,
        enumerator: ((URL) throws -> [(url: URL, mtime: Date, size: Int)])?
    ) -> [URL] {
        (try? listIncidentSpillURLsOnWorker(for: id, in: dir, enumerator: enumerator)) ?? [
            dir.appendingPathComponent(primarySpillFilename(for: id)),
            dir.appendingPathComponent(secondarySpillFilename(for: id)),
        ]
    }

    private static func hasProtectedSpill(for id: UUID) -> Bool {
        guard let rec = spillProtectionByIncident[id] else { return false }
        return !rec.protectedFilenames.isEmpty || rec.hasUncertainDirectoryInventory
    }

    private static func hasUncertainInventory(for id: UUID) -> Bool {
        spillProtectionByIncident[id]?.hasUncertainDirectoryInventory ?? false
    }

    private static func protectedFilenames(for id: UUID, extraProtected: Set<String> = []) -> Set<String> {
        var set = spillProtectionByIncident[id]?.protectedFilenames ?? []
        set.formUnion(extraProtected)
        return set
    }

    /// Captures an immutable snapshot of ALL protected filenames (including primary, secondary,
    /// versioned files, AND every other open window's adopted backing spill so quota cleanup for
    /// incident B can NEVER evict an open window A's sole backing file while A relies on
    /// `.alreadyPreserved`) and verified RAM-backed duplicate versions (H15-06, H15-16, H16-02, H21-02).
    private static func captureQuotaRedundancySnapshot(
        writingIncidentID: UUID,
        protectedIncidentFilenames: Set<String>,
        isTerminationBatch: Bool = false
    ) -> QuotaRedundancySnapshot {
        var protectedFilenames: Set<String> = []
        for (_, record) in spillProtectionByIncident {
            protectedFilenames.formUnion(record.protectedFilenames)
        }
        protectedFilenames.formUnion(protectedIncidentFilenames)
        // Pin every OTHER open window's adopted backing spill on disk so quota cleanup for
        // `writingIncidentID` never evicts a version that another open window still treats as saved (H21-02).
        for (incID, openWindow) in retained where incID != writingIncidentID && !openWindow.isClosed {
            if let backing = openWindow.adoptedBackingSpillOnDisk {
                protectedFilenames.insert(backing.filename)
            }
            if let adoptedByFilename = activeEditorAdoptedSlotVersions[incID] {
                protectedFilenames.formUnion(adoptedByFilename.keys)
            }
        }

        // H-01: During a termination batch (or whenever any termination spill save is active),
        // process memory (`preservedStates`) will NOT survive exit — never count it as a
        // duplicate copy eligible for quota eviction!
        let hasActiveTerminationSaves = isTerminationBatch
            || !activeStandaloneTerminationSpillByIncident.isEmpty
            || !pendingFollowUpTerminationSpillByIncident.isEmpty
        var backedVersionByFilename: [String: UUID] = [:]
        var backedVersionByIncidentPrefix: [String: UUID] = [:]
        if !hasActiveTerminationSaves {
            for (incID, state) in preservedStates {
                guard let version = state.stateVersion else { continue }
                let primaryName = primarySpillFilename(for: incID)
                if !protectedFilenames.contains(primaryName) {
                    backedVersionByFilename[primaryName] = version
                }
                backedVersionByIncidentPrefix[incID.uuidString] = version
            }
        }
        return QuotaRedundancySnapshot(
            protectedFilenames: protectedFilenames,
            backedVersionByFilename: backedVersionByFilename,
            backedVersionByIncidentPrefix: backedVersionByIncidentPrefix
        )
    }

    private static func incidentPrefix(forSpillFilename filename: String) -> String? {
        guard filename.hasSuffix(".json") else { return nil }
        if let range = filename.range(of: ".draft-") {
            return String(filename[..<range.lowerBound])
        }
        if filename.hasSuffix(".new-draft.json") {
            return String(filename.dropLast(".new-draft.json".count))
        }
        return String(filename.dropLast(".json".count))
    }

    /// Transactionally encodes, coordinates interprocess inventory/publication (`H24-03`),
    /// restricts retirement strictly to `allowedRetirableFilenames` (protecting any unexpected
    /// concurrent sibling versions and reporting them for conflict reconciliation, `H24-03`),
    /// makes the decision to commit and retire predecessors IRREVOCABLE BEFORE unlinking any
    /// predecessor (`H24-01`), binds in-place replacement to predecessor identity and parent
    /// discard coordination (`H24-07`), and records any failed sibling retirement as pending
    /// cleanup debt whose disk bytes remain counted in quota (`H24-12`).
    private static func writeSpillStateOnWorker(
        _ state: PreservedMaterialState,
        for id: UUID,
        protectedIncidentFilenames: Set<String>,
        allowedRetirableFilenames: Set<String> = [],
        postCommitRetirableFilenames: Set<String> = [],
        expectedRetirableIdentities: [String: RetirableSpillIdentity] = [:],
        pendingCleanupDebtNames: Set<String> = [],
        requireExclusiveFreshDestination: Bool = false,
        preferredTargetName: String? = nil,
        commitArbiter: SpillCommitArbiter? = nil,
        useExclusiveVersionedFilename: Bool = true,
        dir: URL,
        maxEntryBytes: Int,
        maxTotalBytes: Int,
        redundancy: QuotaRedundancySnapshot,
        reader: ((URL) throws -> Data)?,
        writer: ((Data, URL) throws -> Void)?,
        remover: ((URL) throws -> Void)?,
        enumerator: ((URL) throws -> [(url: URL, mtime: Date, size: Int)])?
    ) -> SpillWriteOutcome {
        if let commitArbiter, !Self.isSpillCommitArbiterActive(commitArbiter) {
            return .superseded
        }
        guard state.approximateByteSize <= maxEntryBytes else { return .entryTooLarge }
        let useInterprocessLock = (writer == nil && remover == nil && enumerator == nil)
        do {
            return try Self.withInterprocessSpillLock(in: dir, enabled: useInterprocessLock) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                if useInterprocessLock {
                    // H26-19: Reconcile any interrupted discard transactions before scanning quota!
                    Self.reconcileInterruptedDiscardTransactionsLocked(in: dir)
                }
                let data = try JSONEncoder().encode(state)
                guard data.count <= maxTotalBytes else { return .entryTooLarge }

                var pendingStagedDiscardBytes = 0
                let entries: [(url: URL, mtime: Date, size: Int)]
                if let enumerator {
                    entries = try enumerator(dir)
                } else {
                    let files = try FileManager.default.contentsOfDirectory(
                        at: dir,
                        includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
                    )
                    var collected: [(url: URL, mtime: Date, size: Int)] = []
                    for file in files {
                        let name = file.lastPathComponent
                        if file.pathExtension == "json" && !name.hasPrefix(Self.discardTransactionPrefix) {
                            let vals = try file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                            guard vals.isRegularFile == true, vals.isSymbolicLink != true else { continue }
                            guard let sz = vals.fileSize, sz >= 0 else {
                                throw CocoaError(.fileReadUnknown)
                            }
                            collected.append((file, vals.contentModificationDate ?? .distantPast, sz))
                        } else if (name.hasPrefix(Self.discardStagePrefix) && file.pathExtension == "tmp")
                            || (name.hasPrefix(Self.discardRollbackPrefix) && file.pathExtension == "bak") {
                            // H26-19 & H28-07: Count any active/pending staged discard or rollback
                            // bytes toward spill quota without ever evicting active writer files!
                            let vals = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                            guard vals.isRegularFile == true, vals.isSymbolicLink != true else { continue }
                            guard let sz = vals.fileSize, sz >= 0 else {
                                throw CocoaError(.fileReadUnknown)
                            }
                            pendingStagedDiscardBytes += sz
                        }
                    }
                    entries = collected
                }

                // H22-03, H24-03, H25-03: Protect explicitly protected filenames, pending cleanup
                // debt files (counted in quota until deleted, H24-12), unexpected concurrent
                // siblings, AND any retirable/in-place candidate whose live file revision or
                // stateVersion no longer matches the adopted version!
                var effectiveProtected = redundancy.protectedFilenames
                    .union(protectedIncidentFilenames)
                    .union(pendingCleanupDebtNames)
                let existingNames = Set(entries.map { $0.url.lastPathComponent })
                let sizeByName = Dictionary(entries.map { ($0.url.lastPathComponent, $0.size) }, uniquingKeysWith: { first, _ in first })
                var unexpectedSiblings: [String] = []
                var verifiedAllowedRetirable = allowedRetirableFilenames
                var verifiedPostCommitRetirable = postCommitRetirableFilenames
                var effectivePreferredTargetName = preferredTargetName
                if requireExclusiveFreshDestination {
                    for name in existingNames where isSpillFilename(name, for: id) {
                        effectiveProtected.insert(name)
                    }
                    verifiedAllowedRetirable = []
                    verifiedPostCommitRetirable = []
                    effectivePreferredTargetName = nil
                } else {
                    let knownReconciledNames = allowedRetirableFilenames.union(postCommitRetirableFilenames)
                    for name in existingNames where isSpillFilename(name, for: id) {
                        if knownReconciledNames.contains(name) || name == preferredTargetName {
                            // H25-03: Verify every retirable/in-place candidate against its adopted
                            // stateVersion and fileRevision under the spill lock — including
                            // `postCommitRetirableFilenames` held in `protectedIncidentFilenames`
                            // for pre-commit peak-quota accounting (`Keep Both`)!
                            let verified: RetirableVerification
                            if let expected = expectedRetirableIdentities[name] {
                                verified = Self.verifyRetirableSpillFile(
                                    at: dir.appendingPathComponent(name),
                                    expected: expected,
                                    maxTotalBytes: maxTotalBytes,
                                    reader: reader
                                )
                            } else {
                                verified = .divergedOrUnreadable
                            }
                            switch verified {
                            case .matches, .absent:
                                break
                            case .divergedOrUnreadable:
                                effectiveProtected.insert(name)
                                unexpectedSiblings.append(name)
                                verifiedAllowedRetirable.remove(name)
                                verifiedPostCommitRetirable.remove(name)
                                if effectivePreferredTargetName == name {
                                    effectivePreferredTargetName = nil
                                }
                            }
                        } else if !effectiveProtected.contains(name) {
                            effectiveProtected.insert(name)
                            unexpectedSiblings.append(name)
                        }
                    }
                    unexpectedSiblings.sort()
                }

                let primaryName = primarySpillFilename(for: id)
                let secondaryName = secondarySpillFilename(for: id)
                let targetName: String
                let createdFreshExclusiveTarget: Bool
                if requireExclusiveFreshDestination {
                    var candidate = versionedSpillFilename(for: id)
                    while existingNames.contains(candidate) || effectiveProtected.contains(candidate) {
                        candidate = versionedSpillFilename(for: id)
                    }
                    targetName = candidate
                    createdFreshExclusiveTarget = true
                } else if let effectivePreferredTargetName, !effectiveProtected.contains(effectivePreferredTargetName) {
                    targetName = effectivePreferredTargetName
                    createdFreshExclusiveTarget = !existingNames.contains(effectivePreferredTargetName)
                } else if useExclusiveVersionedFilename {
                    var candidate = versionedSpillFilename(for: id)
                    while existingNames.contains(candidate) || effectiveProtected.contains(candidate) {
                        candidate = versionedSpillFilename(for: id)
                    }
                    targetName = candidate
                    createdFreshExclusiveTarget = true
                } else if !effectiveProtected.contains(primaryName) {
                    targetName = primaryName
                    createdFreshExclusiveTarget = !existingNames.contains(primaryName)
                } else if !effectiveProtected.contains(secondaryName) {
                    targetName = secondaryName
                    createdFreshExclusiveTarget = !existingNames.contains(secondaryName)
                } else {
                    var candidate = versionedSpillFilename(for: id)
                    while existingNames.contains(candidate) || effectiveProtected.contains(candidate) {
                        candidate = versionedSpillFilename(for: id)
                    }
                    targetName = candidate
                    createdFreshExclusiveTarget = true
                }
                let target = dir.appendingPathComponent(targetName)

                // Never overwrite a protected filename even if it somehow appeared in `entries`.
                guard !effectiveProtected.contains(targetName) else {
                    return .quotaExceeded
                }

                // H24-03 & H25-03: Restrict retirement STRICTLY to `verifiedAllowedRetirable`
                // (whose live revision & stateVersion matched under lock!), NEVER retiring
                // diverged replacements, unexpected concurrent siblings, or pending cleanup debt!
                let replaceableSameIncidentURLs: [URL]
                if !requireExclusiveFreshDestination && !verifiedAllowedRetirable.isEmpty {
                    replaceableSameIncidentURLs = entries.compactMap { entry in
                        let name = entry.url.lastPathComponent
                        guard name != targetName,
                              isSpillFilename(name, for: id),
                              verifiedAllowedRetirable.contains(name),
                              !effectiveProtected.contains(name) else { return nil }
                        return entry.url
                    }
                } else {
                    replaceableSameIncidentURLs = []
                }
                let replaceableSameIncidentNames = Set(replaceableSameIncidentURLs.map(\.lastPathComponent))

                // When writing a fresh exclusive target that will retire `replaceableSameIncidentURLs`
                // ONLY AFTER publication, note that during the write itself (for tight quota where
                // `protectedIncidentFilenames` is empty), existing adopted files are excluded from
                // the post-retirement steady-state quota ONLY if they are in `replaceableSameIncidentNames`
                // (not protected, not pending cleanup debt, not unexpected siblings!).
                let otherEntries = entries.filter {
                    let name = $0.url.lastPathComponent
                    return name != targetName && !replaceableSameIncidentNames.contains(name)
                }
                var soleCopyBytes = pendingStagedDiscardBytes
                var disposableEntries: [(url: URL, mtime: Date, size: Int)] = []
                for entry in otherEntries {
                    let name = entry.url.lastPathComponent
                    if effectiveProtected.contains(name) {
                        soleCopyBytes += entry.size
                        continue
                    }
                    let expectedVersion: UUID? = redundancy.backedVersionByFilename[name]
                        ?? Self.incidentPrefix(forSpillFilename: name).flatMap { redundancy.backedVersionByIncidentPrefix[$0] }
                    if let expectedVersion {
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

                guard soleCopyBytes + data.count <= maxTotalBytes else {
                    return .quotaExceeded
                }

                if let commitArbiter, !Self.isSpillCommitArbiterActive(commitArbiter) {
                    return .superseded
                }

                let totalBeforeWrite = soleCopyBytes + disposableEntries.reduce(0) { $0 + $1.size } + data.count
                let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
                if totalBeforeWrite > maxTotalBytes {
                    var remainingTotal = totalBeforeWrite
                    for entry in disposableEntries.sorted(by: { $0.mtime < $1.mtime }) {
                        guard remainingTotal > maxTotalBytes else { break }
                        if let commitArbiter, !Self.isSpillCommitArbiterActive(commitArbiter) {
                            return .superseded
                        }
                        do {
                            try effectiveRemover(entry.url)
                            remainingTotal -= entry.size
                        } catch {
                            continue
                        }
                    }
                    if remainingTotal > maxTotalBytes {
                        return .quotaExceeded
                    }
                }

                // Publish `target` under the coordinated SpillCommitArbiter (`H24-01`, `H24-07`):
                var writtenFileRevision: BoundedFileReader.FileRevisionSnapshot? = nil
                if createdFreshExclusiveTarget {
                    if let commitArbiter, !Self.isSpillCommitArbiterActive(commitArbiter) {
                        return .superseded
                    }
                    if let writer {
                        try writer(data, target)
                        writtenFileRevision = PrivateFileWriter.lstatRevision(at: target)
                    } else {
                        let rawRev = try PrivateFileWriter.writeAtomicWithExpectation(data, to: target, expectation: .mustNotExist)
                        // R45 Host F-02: Require verified publication revision or bounded exact-byte
                        // readback with stable identity before committing or retiring predecessors.
                        guard let verifiedRev = PrivateFileWriter.verifyPublishedBytesAndRevision(
                            at: target,
                            expectedData: data,
                            returnedRevision: rawRev
                        ) else {
                            // Protect destination (do not unlink `target`!) and keep predecessors intact.
                            return .ioFailed(DestinationPublicationError.destinationChanged)
                        }
                        writtenFileRevision = verifiedRev
                    }
                    // H24-01 & H26-20: Make the decision to adopt `target` and retire predecessors
                    // IRREVOCABLE BEFORE touching ANY predecessor, publishing `writtenFileRevision`
                    // alongside `target` so main-thread watchdogs/thaw never block on `lstat`!
                    if let commitArbiter, !Self.tryCommitExclusiveWrite(commitArbiter, targetURL: target, fileRevision: writtenFileRevision) {
                        try? effectiveRemover(target)
                        return .superseded
                    }
                } else {
                    // H24-07: In-place replacement of an existing retiring slot under tight quota!
                    // Bind replacement to predecessor identity and enter `.committingInPlace` so any
                    // concurrent parent discard coordinates with this write across rotated queues!
                    let expectedPredecessorRev = expectedRetirableIdentities[targetName]?.fileRevision
                        ?? PrivateFileWriter.lstatRevision(at: target)
                    if let commitArbiter, !Self.tryBeginInPlaceCommit(commitArbiter, targetURL: target) {
                        return .superseded
                    }
                    if let writer {
                        do {
                            try writer(data, target)
                        } catch {
                            if let commitArbiter {
                                Self.abortInPlaceCommit(commitArbiter)
                            }
                            throw error
                        }
                        writtenFileRevision = PrivateFileWriter.lstatRevision(at: target)
                    } else {
                        // Never recreate a deleted file during an in-place replacement!
                        // H27-10: Abort the in-place commit arbiter (`phase = .cancelled`) rather
                        // than calling `finishInPlaceCommitOrDiscard` so a watchdog never adopts
                        // an unwritten Keep Both merge as committed!
                        guard let expectedPredecessorRev,
                              let liveRev = PrivateFileWriter.lstatRevision(at: target),
                              liveRev == expectedPredecessorRev else {
                            if let commitArbiter {
                                Self.abortInPlaceCommit(commitArbiter)
                            }
                            return .superseded
                        }
                        do {
                            let rawRev = try PrivateFileWriter.writeAtomicWithExpectation(
                                data,
                                to: target,
                                expectation: .replaceExisting(expectedPredecessorRev)
                            )
                            // R45 Host F-02: Same byte+identity verification for in-place commits!
                            guard let verifiedRev = PrivateFileWriter.verifyPublishedBytesAndRevision(
                                at: target,
                                expectedData: data,
                                returnedRevision: rawRev
                            ) else {
                                if let commitArbiter {
                                    Self.abortInPlaceCommit(commitArbiter)
                                }
                                return .ioFailed(DestinationPublicationError.destinationChanged)
                            }
                            writtenFileRevision = verifiedRev
                        } catch {
                            if let commitArbiter {
                                Self.abortInPlaceCommit(commitArbiter)
                            }
                            throw error
                        }
                    }
                    if let commitArbiter, !Self.finishInPlaceCommitOrDiscard(commitArbiter, targetURL: target, fileRevision: writtenFileRevision) {
                        // Parent discard claimed the incident while in-place write was executing!
                        try? effectiveRemover(target)
                        return .superseded
                    }
                }

                // Committed irrevocably! Retire ONLY `replaceableSameIncidentURLs` plus any
                // explicitly reconciled `verifiedPostCommitRetirable` (which WERE counted in peak
                // quota during publication AND identity-verified under lock above!) and record any
                // failed removal as pending cleanup debt (`H24-12`, `H25-03`).
                var urlsToRetire = replaceableSameIncidentURLs
                if !requireExclusiveFreshDestination && !verifiedPostCommitRetirable.isEmpty {
                    let existingRetireNames = Set(urlsToRetire.map(\.lastPathComponent))
                    for entry in entries {
                        let name = entry.url.lastPathComponent
                        guard name != targetName,
                              isSpillFilename(name, for: id),
                              verifiedPostCommitRetirable.contains(name),
                              !existingRetireNames.contains(name),
                              !pendingCleanupDebtNames.contains(name) else { continue }
                        urlsToRetire.append(entry.url)
                    }
                }
                var failedRetirements: [PendingSiblingCleanupItem] = []
                for oldURL in urlsToRetire {
                    do {
                        try effectiveRemover(oldURL)
                    } catch {
                        if !isNoSuchFileError(error) {
                            let fname = oldURL.lastPathComponent
                            let expectedID = expectedRetirableIdentities[fname]
                            failedRetirements.append(PendingSiblingCleanupItem(
                                url: oldURL,
                                filename: fname,
                                byteSize: sizeByName[fname] ?? 0,
                                errorDescription: error.localizedDescription,
                                expectedStateVersion: expectedID?.stateVersion,
                                expectedFileRevision: expectedID?.fileRevision,
                                survivorURL: target,
                                survivorExpectedStateVersion: state.stateVersion,
                                survivorExpectedFileRevision: writtenFileRevision
                            ))
                        }
                    }
                }
                return .succeeded(
                    url: target,
                    fileRevision: writtenFileRevision,
                    committedIrrevocably: true,
                    failedRetirements: failedRetirements,
                    unexpectedSiblings: unexpectedSiblings
                )
            }
        } catch {
            return .ioFailed(error)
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
        let revision: BoundedFileReader.FileRevisionSnapshot? = exists
            ? BoundedFileReader.FileRevisionSnapshot(st)
            : nil
        do {
            let data: Data
            if let reader {
                data = try reader(file)
                guard data.count <= maxTotalBytes else {
                    throw CocoaError(.fileReadTooLarge)
                }
            } else {
                data = try BoundedFileReader.read(file, maxBytes: maxTotalBytes, rejectSymlink: true)
            }
            let state = try JSONDecoder().decode(PreservedMaterialState.self, from: data)
            return .restored(state, fileURL: file, fileRevision: revision)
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
        spillingEvictedStates.removeAll()
        preservedOrder.removeAll()
        spillProtectionByIncident.removeAll()
        activeEditorAdoptedSlotVersions.removeAll()
        closedVerifiedBackingByIncident.removeAll()
        liveSessionDiagnosticsToggleByIncident.removeAll()
        activeStandaloneTerminationSpillByIncident.removeAll()
        pendingFollowUpTerminationSpillByIncident.removeAll()
        incidentsWithSpillFiles.removeAll()
        materialReadSlotLock.lock()
        activeMaterialReadSlots = 0
        maxObservedMaterialReadSlotsForTesting = 0
        coalescedMaterialSlotWaiters.removeAll()
        materialReadSlotLock.unlock()
        maxConcurrentMaterialReadSlotsForTesting = nil
        spillSummaryByIncident.removeAll()
        materialEditRevisionByIncident.removeAll()
        activeSpillSaveTokens.removeAll()
        activeSpillSaveBatchID = nil
        unresolvedFailedSpillByIncident.removeAll()
        unresolvedPreservedConflictsByIncident.removeAll()
        detachedPreservedConflictPresenterForTesting = nil
        unresolvedCleanupFailuresByIncident.removeAll()
        unresolvedUnclaimedDiscardByIncident.removeAll()
        durableClosedStateVersionByIncident.removeAll()
        pendingSiblingCleanupDebtByIncident.removeAll()
        activeDiscardRecoveryByIncident.removeAll()
        spillBatchOutcomes.removeAll()
        activeSpillSaveHadFailureOrDirtyEdit = false
        for waiter in spillSaveTerminationWaiters { waiter.timer.cancel() }
        spillSaveTerminationWaiters.removeAll()
        busyOperationTimeoutForTesting = nil
        materialExportSupplementTimeoutForTesting = nil
        confirmBackingFileDivergenceForTesting = nil
        beforeDiscardEnumerationHookForTesting = nil
        beforeDiscardCommitPointHookForTesting = nil
        afterDiscardCommitPointHookForTesting = nil
        detachedZIPRetryDestinationProviderForTesting = nil
        detachedZIPRetryCompletionForTesting = nil
        productionDiscardLstatForTesting = nil
        productionDiscardUnlinkForTesting = nil
        productionDiscardRenameForTesting = nil
        beforeKeepBothMainDeliveryHookForTesting = nil
        spillLockTimeoutForTesting = nil
        discardTxLock.withLock { activeDiscardTransactionIDs.removeAll() }
        lastOversizedCloseOfferedPlainTextForTesting = false
        lastOversizedCloseOfferedZIPForTesting = false
        lastOversizedCloseOfferedSaveReportForTesting = false
        lastOversizedCloseDiagnosedSizeLimitForTesting = false
        lastOversizedCloseIncidentForTesting = nil
        spillQueueLock.lock()
        abandonedSpillWorkers.removeAll()
        activeSpillWorker = SpillWorkerQueue(label: "com.xykong.Markdown.FeedbackMaterialSpillIO.reset.\(nextSpillWorkerSerial)")
        nextSpillWorkerSerial &+= 1
        spillQueueLock.unlock()
        spillCommitLock.lock()
        activeSpillCommitArbiterByIncident.removeAll()
        inFlightSpillArbitersByIncident.removeAll()
        spillCommitLock.unlock()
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
    /// Injectable destination & file writer hooks for ZIP and plain-text Save As recovery (H13-12, H25-04, H35-02).
    var saveZIPDestinationProviderForTesting: (() -> URL?)?
    var savePlainTextDestinationProviderForTesting: (() -> URL?)?
    var plainTextFileWriterForTesting: ((String, URL) throws -> Void)?
    var beforePlainTextWriteHookForTesting: ((URL) -> Void)?
    /// Injectable hook observing detached confirmed ZIP save failures after window closure (H14-13).
    var detachedZIPSaveFailurePresenterForTesting: ((ErrorIncident, URL, Error, @escaping () -> Void) -> Void)?
    /// Injectable hook invoked immediately after DestinationPublicationQueue releases a ZIP write
    /// and before main-thread completion delivery so tests can deterministically exercise post-release
    /// destination replacement races (H23-04).
    var afterZIPPublicationReleaseForTesting: ((URL) -> Void)?
    /// Injectable hook invoked inside the off-main post-release ZIP readback verification task
    /// right before bounded revision/digest readback so tests can deterministically delay an earlier
    /// save's verification while a later save runs and fails (R46 Host F-04).
    var beforeZIPPostReleaseVerifyHookForTesting: ((URL) -> Void)?
    /// Injectable timeout override for bounded post-publication ZIP readback verification (R54 Host F-02).
    var zipPostPublishVerifyTimeoutForTesting: TimeInterval?
    /// Injectable byte-reader hook for post-publication ZIP readback verification so tests can
    /// deterministically simulate stalled volumes and verify monotonic timeout settlement (R54 Host F-02).
    var zipPostPublishVerifyReaderForTesting: ((URL, @escaping () -> Bool) throws -> Data)?
    /// Bounded physical worker admission pool capping stalled post-publication ZIP verification reads (R54 Host F-02).
    private static let zipVerifyAdmissionPool = BoundedProbeAdmission(maxActive: 4, maxStalledTotal: 8)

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
    private var spillRecoveryMessageKey: String?
    private var spillConflictBannerState: SpillConflictBannerState?
    /// Backing spill snapshot adopted on open (along with its observed file revision) and kept
    /// intact on disk until a verified replacement write succeeds durably or the user explicitly
    /// discards the draft (H20-03, H25-03).
    private var adoptedBackingSpillOnDisk: (
        filename: String,
        state: PreservedMaterialState,
        fileRevision: BoundedFileReader.FileRevisionSnapshot?
    )?
    /// True when the live editor started from or kept edits alongside protected disk versions
    /// without single-file ownership so small (<=24 MiB) edits still persist to a new file on
    /// close or quit (`H25-08`, `H26-05`).
    private var hasDirtyOriginFromProtectedDiskSpill = false
    /// Preserves the missing backing filename after the user chooses Keep Open so subsequent close
    /// re-prompts or quit saves a fresh version until explicit deletion acceptance or durable save (`H26-18`).
    private var pendingMissingBackingFilename: String? = nil
    /// Tracks the latest explicit diagnostics inclusion toggle per incident in this live session
    /// (from either the parent report window or the materials window), paired with its value and
    /// revision so closing/reopening the materials window preserves a live session opt-out while
    /// reopening with a stale unedited draft still adopts saved spill preferences (`H-03`, `H21-03`).
    private struct LiveSessionDiagnosticsToggle {
        let includeDiagnostics: Bool
        let revision: UInt64
    }
    private static var liveSessionDiagnosticsToggleByIncident: [UUID: LiveSessionDiagnosticsToggle] = [:]

    static func recordLiveSessionDiagnosticsToggle(
        for incidentID: UUID,
        includeDiagnostics: Bool,
        revision: UInt64
    ) {
        if let existing = liveSessionDiagnosticsToggleByIncident[incidentID],
           existing.revision > revision {
            return
        }
        liveSessionDiagnosticsToggleByIncident[incidentID] = LiveSessionDiagnosticsToggle(
            includeDiagnostics: includeDiagnostics,
            revision: revision
        )
    }

    static func clearLiveSessionDiagnosticsToggle(for incidentID: UUID) {
        liveSessionDiagnosticsToggleByIncident.removeValue(forKey: incidentID)
    }

    /// True once the user explicitly changed diagnostics inclusion in this live session so a
    /// restored spill with a higher numeric revision from a previous launch cannot reverse it (`H25-09`, `H-03`).
    private var sessionDiagnosticsToggleModified = false
    /// Tracks revisions inherited purely from a provisional or explicit saved-version load (as
    /// opposed to genuine subsequent user or live-parent edits) so choosing another saved version
    /// adopts its matching notes and diagnostic content together while preserving explicit session
    /// opt-outs and newer parent redactions (`H28-11`).
    private var provisionalNotesRevision: UInt64? = nil
    private var provisionalDiagToggleRevision: UInt64? = nil
    private var provisionalDiagContentRevision: UInt64? = nil
    /// Highest persisted edit revision observed during a provisional multi-version conflict probe,
    /// distinguishing later explicit parent edits from pre-selection provisional state (H35-04).
    private var maxScannedRevisionAtProvisionalConflict: UInt64 = 0
    /// True only when an unreadable-spill recovery banner actually occurred in this window,
    /// preventing clean multi-version conflicts from claiming an earlier unreadable failure (H35-13).
    private var hadPriorUnreadableSpillFailure = false
    /// Snapshot fingerprint captured when entering unreadable or multi-version conflict state so
    /// Resolve Drafts detects genuine local edits rather than synthetic revision bumps (H35-13).
    private var materialEditFingerprintAtConflictOrUnreadable: PersistedEditFingerprint? = nil
    /// Latches once genuine local edits occur while a spill probe is unreadable, timed out, or in
    /// conflict so repeated failed retries never reset the comparison baseline and overwrite edits (R41 F-03).
    private var hasLocalEditsDuringUnreadableOrConflict = false
    internal private(set) var lastConflictPromptInformativeTextForTesting: String? = nil
    private var activeDocumentChooseCancelFlag: MaterialReadCancelFlag? = nil
    private var activeResourceValidationCancelFlag: MaterialReadCancelFlag? = nil
    private var pendingDocumentSlotWaiterID: UUID? = nil
    private var pendingResourceSlotWaiterID: UUID? = nil
    private var pendingCoalescedDocumentURL: URL? = nil
    private var pendingCoalescedResourceValidation: (
        urls: [URL],
        validator: ((String, URL, [URL], UUID) -> Bool)?,
        completion: ((Bool) -> Void)?
    )? = nil
    var documentReaderWithCancelForTesting: ((URL, @escaping () -> Bool) throws -> FeedbackReproduction.Snapshot)?
    var resourceValidatorWithCancelForTesting: ((String, URL, [URL], UUID, @escaping () -> Bool) -> Bool)?
    /// Optional replacement confirmation providers for GUI reproduction ZIP and plain-text saves (`H28-04`).
    var zipReplaceConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
    var plainTextReplaceConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
    private struct DurableManualSaveEntry {
        let destinationKey: String
        let destinationURL: URL
        let contentDigest: String
        let fileRevision: BoundedFileReader.FileRevisionSnapshot?
        let archiveDigestSHA256: String?
        let expectedPlainTextByteCount: Int?
        let requiresDiskSurvivalCheck: Bool
    }

    /// Destination-bound manual save tracking so saving slot B to the same path as slot A
    /// invalidates A's coverage and quit verifies distinct surviving files off-main (H22-01, H23-04, H24-05, H24-13).
    private var durablySavedByDestination: [String: DurableManualSaveEntry] = [:]
    private var hadSpillSaveFailureBeforeManualRescue = false
    private var hasUncertainSpillInventory = false
    private var hasUnresolvedLocalSnapshotFromOpen = false
    private var spillFilesOwnedByUnsavedCloseAttempt: Set<String> = []
    private var pendingCloseFingerprint: PersistedEditFingerprint?
    private var pendingCloseOwnerValidationRevision: UInt64?
    private var spillSaveOperationToken: UInt64 = 0
    private var activeTrackedSpillSaveToken: UUID?
    private var activeSpillCommitArbiter: SpillCommitArbiter?
    private var activeSpillSaveWorkerID: UUID?
    private var activeSpillProbeWorkerID: UUID?
    private var activeSpillSavePendingState: PreservedMaterialState?
    private var activeSpillProbeWatchdog: DispatchWorkItem?
    private var activeDocumentChooseWatchdog: DispatchWorkItem?
    private var activeResourceValidationWatchdog: DispatchWorkItem?
    private var activeSpillSaveWatchdog: DispatchWorkItem?
    /// Snapshots currently backed by protected spill files on disk so closing without edits
    /// reuses them directly instead of writing a duplicate third copy (H17-02).
    private var protectedDiskSnapshotsOnOpen: [(filename: String, state: PreservedMaterialState)] = []
    private let failureControlsStack = NSStackView()
    private let failureDisclosureLabel = NSTextField(wrappingLabelWithString: "")
    private let includeFailureDiagnosticsCheckbox = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
    private let reportFailureButton = NSButton(title: ErrorFeedback.text("Report This Problem"), target: nil, action: nil)
    private let reviewFailureButton = NSButton(title: ErrorFeedback.text("Review Feedback…"), target: nil, action: nil)
    /// R43 Host F-01 & R44 Host F-06: Incident-scoped collection of unresolved displaced competing
    /// files preserved during ZIP, plain-text, or report-copy replacement. Independent of transient
    /// operation status so editing resources/documents, saving another ZIP, or completing an older
    /// rescue never drops another pending displaced file.
    struct PreservedConflictRecord: Identifiable {
        let id: UUID
        let incidentID: UUID
        let url: URL
        let isHidden: Bool
        let defaultFilename: String
        let allowedFileTypes: [String]?
        let guidance: String
        let recoveryTitle: String
        let recoveryAction: () -> Void
    }
    private static var unresolvedPreservedConflictsByIncident: [UUID: [PreservedConflictRecord]] = [:]
    static var detachedPreservedConflictPresenterForTesting: ((PreservedConflictRecord) -> Void)?

    private let preservedConflictButton = NSButton(title: "", target: nil, action: nil)
    private let dismissPreservedConflictButton = NSButton(title: ErrorFeedback.text("Dismiss"), target: nil, action: nil)
    private let preservedConflictStack = NSStackView()
    static var preservedConflictDestinationProviderForTesting: (() -> URL?)?
    static var preservedConflictRevealHandlerForTesting: ((URL) -> Void)?
    static var preservedConflictObserverForTesting: ((URL, Bool, String, @escaping () -> Void) -> Void)?

    internal var activePreservedConflictForTesting: (url: URL, isHidden: Bool, buttonTitle: String, isButtonHidden: Bool)? {
        guard let active = Self.unresolvedPreservedConflictsByIncident[draft.incident.id]?.last else { return nil }
        return (active.url, active.isHidden, preservedConflictButton.title, preservedConflictButton.isHidden)
    }

    internal static func unresolvedPreservedConflictsForTesting(for incidentID: UUID) -> [PreservedConflictRecord] {
        unresolvedPreservedConflictsByIncident[incidentID] ?? []
    }

    internal func triggerPreservedConflictRecoveryForTesting(id: UUID? = nil) {
        if let id,
           let match = Self.unresolvedPreservedConflictsByIncident[draft.incident.id]?.first(where: { $0.id == id }) {
            match.recoveryAction()
            return
        }
        activatePreservedConflictRecovery()
    }

    internal func dismissPreservedConflictForTesting(id: UUID? = nil) {
        if let id {
            Self.retirePreservedConflict(incidentID: draft.incident.id, recordID: id)
            syncPreservedConflictVisibility()
        } else {
            dismissActivePreservedConflict()
        }
    }

    enum SpillRestoreRetryStartResult: Equatable {
        case noOpenWindow
        case started
        case alreadyInFlight
        case deferredBehindSave
    }

    /// R43 Host F-04 & R44 Host F-05: Explicitly reports whether a targeted spill re-probe
    /// actually started inside the retained open editor for `incidentID`, or was deferred behind
    /// an active close/spill save so the parent never enters a permanent loading state.
    static func retrySpillRestoreIfOpenDetailed(for incidentID: UUID) -> SpillRestoreRetryStartResult {
        guard let controller = retained[incidentID], !controller.isClosed else { return .noOpenWindow }
        return controller.startSpillRestoreRetry()
    }

    @discardableResult
    static func retrySpillRestoreIfOpen(for incidentID: UUID) -> Bool {
        switch retrySpillRestoreIfOpenDetailed(for: incidentID) {
        case .started, .alreadyInFlight:
            return true
        case .noOpenWindow, .deferredBehindSave:
            return false
        }
    }

    /// R46 Host F-02 & F-05: Brings an already-open materials window for `incidentID` forward and
    /// launches its draft-conflict resolution prompt when awaiting a version choice.
    @discardableResult
    static func focusAndResolveSpillConflictIfOpen(for incidentID: UUID) -> Bool {
        guard let controller = retained[incidentID], !controller.isClosed else { return false }
        if !FeedbackPanelStyle.isRunningUnderXCTest {
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.makeKeyAndOrderFront(nil)
        }
        if controller.hasSpillConflict && !controller.isSpillRestoreInFlight && !controller.isSpillSaveInFlight {
            _ = controller.startSpillRestoreRetry()
        }
        return true
    }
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
    private var hasCompletedInitialSpillProbe = false
    private var pendingCloseAfterBusyOperation = false
    private weak var pendingCloseWindow: NSWindow?
    private var isSpillSaveInFlight = false
    private var spillRestoreToken: UInt64 = 0
    private var materialEditRevisionAtUnreadableLoad: UInt64 = 0
    private var pendingCloseDisposition: PendingCloseDisposition = .none
    private var operationFailureRevision: UInt64 = 0
    private var plainTextSaveAttemptID: UInt64 = 0
    private var zipVerificationOperationID: UInt64 = 0
    private(set) var packageURL: URL?
    private var packageDigestSHA256: String?
    private var packageSelectionRevision: UInt64 = 0
    private var activeSnapshotID = UUID()
    /// F-02 & F-03: Tracks which snapshot (`activeSnapshotID` or one of `retainedAlternates`)
    /// owns the live parent general report's fields so multi-version sync and close->quit
    /// reconciliation never mis-merge parent A onto an unrelated alternate C or active B.
    private var liveParentOwnerSnapshotID: UUID? = nil

    private func rotateActiveSnapshotID() {
        let oldID = activeSnapshotID
        let newID = UUID()
        activeSnapshotID = newID
        if liveParentOwnerSnapshotID == oldID {
            liveParentOwnerSnapshotID = newID
        }
    }
    /// H31-04: Stable version UUID for live in-memory export snapshots that rotates ONLY when
    /// export-relevant inputs actually change, preventing repeated current-version retries from
    /// looping on a fresh random UUID while still requiring review after any genuine edit.
    private var liveExportVersionSignature: String? = nil
    private var liveExportVersionID = UUID()
    private var sampleSlot: MaterialSlot
    private var documentSlot: MaterialSlot?
    private var previousDocumentSlot: MaterialSlot?
    private var retainedAlternates: [RetainedConflictSnapshot] = []
    /// Tracks whether the active snapshot's notes were automatically synced from the parent report (H34-01).
    private var activeNotesCopiedFromParent: Bool = true
    /// Bounded physical worker cap & deadline watchdog for `saveZIP()` resource reads (H34-10).
    private static let zipPrepareCapLock = NSLock()
    private static var activePhysicalZIPPrepareCount = 0
    private static let defaultMaxConcurrentZIPPrepares = 2
    internal static var maxConcurrentZIPPreparesForTesting: Int?
    internal static var activePhysicalZIPPrepareCountForTesting: Int {
        zipPrepareCapLock.lock(); defer { zipPrepareCapLock.unlock() }
        return activePhysicalZIPPrepareCount
    }
    private var activePrepareZIPWatchdog: DispatchWorkItem?
    internal var prepareZIPTimeoutForTesting: TimeInterval?
    internal var zipPreparerForTesting: ((String, String, String, UUID, URL?, [URL], String, FeedbackDocumentFormat, FeedbackPreviewWindowScope, Int, Bool, @escaping () -> Bool) throws -> FeedbackReproduction.Package)?
    internal func triggerSaveZIPForTesting() { saveZIP() }
    private var alternateSnapshot: RetainedConflictSnapshot? { retainedAlternates.first }
    private var activeModeIndex = 0
    private var hasUserEditedLocalMaterials = false
    /// Cancellable pre-confirmation preparation arbiter (cancelled on close/edit); confirmed
    /// post-Save-Panel file writes run to completion independently via `DestinationPublicationQueue` (H14-13).
    private var prepareZIPArbiter: ZIPCommitArbiter?
    private var zipCommitArbiter: ZIPCommitArbiter?
    private var zipOperationRevision: UInt64 = 0
    private var suppressMaterialEditRevisionOnClose = false
    private var discardUnsavedKeepFilenames: Set<String> = []
    private var terminationProbeWaitTokens: [UUID] = []
    private var durablyRescuedCompleteFingerprint: PersistedEditFingerprint?
    private var resourceSelectionRevision: UInt64 = 0 {
        didSet {
            if resourceSelectionRevision != oldValue && !suppressMaterialEditRevisionOnClose {
                Self.bumpMaterialEditRevision(for: draft.incident.id)
            }
        }
    }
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
    var allRetainedAlternatesForTesting: [RetainedConflictSnapshot] { retainedAlternates }
    var activeSnapshotIDForTesting: UUID { activeSnapshotID }
    var liveParentOwnerSnapshotIDForTesting: UUID? { liveParentOwnerSnapshotID }
    static func closedPreservedStateForTesting(for id: UUID) -> PreservedMaterialState? { preservedStates[id] }
    var hasAlternateSnapshotForTesting: Bool { !retainedAlternates.isEmpty }
    var hasCompletedInitialSpillProbeForTesting: Bool { hasCompletedInitialSpillProbe }
    func switchToAlternateSnapshotForTesting() { switchAlternateSnapshot() }
    var editorTextForTesting: String { source.string }
    var draftNotesForTesting: String { draft.notes }
    var draftCustomDiagnosticsForTesting: String? { draft.customDiagnostics }
    var includeDiagnosticsStateForTesting: Bool { include.state == .on }
    var statusTextForTesting: String { status.stringValue }
    var statusBannerToneForTesting: FeedbackStatusBanner.Tone? { statusBanner?.currentTone }
    var hasProtectedUnreadableSpillForTesting: Bool { hasProtectedUnreadableSpill }
    var hasUncertainSpillInventoryForTesting: Bool { hasUncertainSpillInventory }
    var hadSpillSaveFailureBeforeManualRescueForTesting: Bool { hadSpillSaveFailureBeforeManualRescue }
    var hasSpillConflictForTesting: Bool { hasSpillConflict }
    func forceSpillConflictForTesting() { hasSpillConflict = true }
    var isSpillRestoreInFlightForTesting: Bool { isSpillRestoreInFlight }
    var isSpillSaveInFlightForTesting: Bool { isSpillSaveInFlight }
    var isClosedForTesting: Bool { isClosed }
    var hasPendingSiblingCleanupForTesting: Bool { !Self.pendingSiblingCleanupItems(for: draft.incident.id).isEmpty }
    var adoptedBackingFilenameForTesting: String? { adoptedBackingSpillOnDisk?.filename }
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
    func saveReportDraftForTesting(completion: ((Bool) -> Void)? = nil) { saveReportDraft(completion: completion) }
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
    var spillRecoveryLabelTextForTesting: String { spillRecoveryLabel.stringValue }
    var activeNotesCopiedFromParentForTesting: Bool { activeNotesCopiedFromParent }
    func setSourceTextForTesting(_ text: String) {
        source.string = text
        commitCurrentEditorText()
        rotateActiveSnapshotID()
        hasUserEditedLocalMaterials = true
        if hasProtectedUnreadableSpill || hasSpillConflict || isSpillRestoreInFlight || !hasCompletedInitialSpillProbe {
            hasLocalEditsDuringUnreadableOrConflict = true
        }
        resourceSelectionRevision &+= 1
    }
    func recordOperationFailureForTesting(_ incident: ErrorIncident) {
        recordOperationFailure(incident)
    }
    static func registerRetainedForTesting(_ controller: FeedbackMaterialWindow) {
        retained[controller.draft.incident.id] = controller
    }
    static func clearRetainedForTesting(incidentID: UUID) {
        retained.removeValue(forKey: incidentID)
    }
    static func markIncidentHasSpillForTesting(_ incidentID: UUID) {
        incidentsWithSpillFiles.insert(incidentID)
    }
    func clickReportFailureForTesting() { reportLastFailure() }
    func clickReviewFailureForTesting() { reviewLastFailure() }
    func clickShowZIPForTesting() { showZIP() }
    func setFailureDiagnosticsIncludedForTesting(_ enabled: Bool) {
        includeFailureDiagnosticsCheckbox.state = enabled ? .on : .off
        toggleFailureDiagnostics()
    }
    func setSpillFailureDiagnosticsIncludedForTesting(_ enabled: Bool) {
        includeSpillFailureDiagnosticsCheckbox.state = enabled ? .on : .off
        toggleSpillFailureDiagnostics()
    }
    var failureDisclosureTextForTesting: String { failureDisclosureLabel.stringValue }
    var spillRecoveryDisclosureTextForTesting: String { spillRecoveryDisclosureLabel.stringValue }
    var reportFailureAccessibilityHelpForTesting: String? { reportFailureButton.accessibilityHelp() }
    var reportSpillFailureAccessibilityHelpForTesting: String? { reportSpillFailureButton.accessibilityHelp() }
    static var retainedCountForTesting: Int { retained.count }
    static var allRetainedForTesting: [FeedbackMaterialWindow] { Array(retained.values) }
    static func retainedForTesting(incidentID: UUID) -> FeedbackMaterialWindow? { retained[incidentID] }
    static func seedClosedPreservedStateForTesting(_ state: PreservedMaterialState, for id: UUID) {
        preservedStates[id] = state
        preservedOrder.removeAll { $0 == id }
        preservedOrder.append(id)
    }
    static var preservedStateCountForTesting: Int { preservedStates.count }
    static var preservedTotalBytesForTesting: Int {
        preservedStates.values.reduce(0) { $0 + $1.approximateByteSize }
    }
    static func resetRetainedAndPreservedForTesting() {
        retained.removeAll()
        preservedStates.removeAll()
        spillingEvictedStates.removeAll()
        preservedOrder.removeAll()
        spillProtectionByIncident.removeAll()
        activeEditorAdoptedSlotVersions.removeAll()
        closedVerifiedBackingByIncident.removeAll()
        liveSessionDiagnosticsToggleByIncident.removeAll()
        activeStandaloneTerminationSpillByIncident.removeAll()
        pendingFollowUpTerminationSpillByIncident.removeAll()
        incidentsWithSpillFiles.removeAll()
        materialReadSlotLock.lock()
        activeMaterialReadSlots = 0
        maxObservedMaterialReadSlotsForTesting = 0
        coalescedMaterialSlotWaiters.removeAll()
        materialReadSlotLock.unlock()
        maxConcurrentMaterialReadSlotsForTesting = nil
        spillSummaryByIncident.removeAll()
        activeSpillSaveTokens.removeAll()
        activeSpillSaveBatchID = nil
        unresolvedFailedSpillByIncident.removeAll()
        unresolvedPreservedConflictsByIncident.removeAll()
        detachedPreservedConflictPresenterForTesting = nil
        unresolvedCleanupFailuresByIncident.removeAll()
        unresolvedUnclaimedDiscardByIncident.removeAll()
        durableClosedStateVersionByIncident.removeAll()
        pendingSiblingCleanupDebtByIncident.removeAll()
        activeDiscardRecoveryByIncident.removeAll()
        spillBatchOutcomes.removeAll()
        activeSpillSaveHadFailureOrDirtyEdit = false
        for waiter in spillSaveTerminationWaiters { waiter.timer.cancel() }
        spillSaveTerminationWaiters.removeAll()
        lastOversizedCloseOfferedPlainTextForTesting = false
        lastOversizedCloseOfferedZIPForTesting = false
        lastOversizedCloseOfferedSaveReportForTesting = false
        lastOversizedCloseDiagnosedSizeLimitForTesting = false
        lastOversizedCloseIncidentForTesting = nil
        materialExportSupplementTimeoutForTesting = nil
        confirmBackingFileDivergenceForTesting = nil
        chooseSpillRestoreVersionForTesting = nil
        reviewPackageAlertPresenterForTesting = nil
        preservedConflictDestinationProviderForTesting = nil
        preservedConflictRevealHandlerForTesting = nil
        preservedConflictObserverForTesting = nil
        spillQueueLock.lock()
        abandonedSpillWorkers.removeAll()
        activeSpillWorker = SpillWorkerQueue(label: "com.xykong.Markdown.FeedbackMaterialSpillIO.reset.\(nextSpillWorkerSerial)")
        nextSpillWorkerSerial &+= 1
        spillQueueLock.unlock()
        spillCommitLock.lock()
        activeSpillCommitArbiterByIncident.removeAll()
        inFlightSpillArbitersByIncident.removeAll()
        spillCommitLock.unlock()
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
        case .fallbackKeptSeparate:
            // Interpolate the actual rendered picker title (and restore button title ONLY when
            // `previousDocumentSlot` is available so we never reference a hidden button, H20-17, H21-17).
            let pickerTitle = ErrorFeedback.text("Failed fragment")
            if previousDocumentSlot != nil {
                let restoreTitle = ErrorFeedback.text("Restore Previous Document")
                status.stringValue = String(
                    format: ErrorFeedback.text("Kept your existing fragment separately. Switch to %1$@ to view it, or choose %2$@."),
                    pickerTitle,
                    restoreTitle
                )
            } else {
                status.stringValue = String(
                    format: ErrorFeedback.text("Kept your existing fragment separately. Switch to %1$@ to view it."),
                    pickerTitle
                )
            }
        case .savedPlainText(let descriptor, _):
            let base = ErrorFeedback.text("Saved draft text locally.")
            status.stringValue = "\(base) (\(descriptor.localizedLabel()))"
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
        case .fallbackKeptSeparate:
            banner.applyTone(.warning)
        case .key(_, let tone), .savedPlainText(_, let tone), .literal(_, let tone):
            banner.applyTone(tone)
        }
    }

    /// Re-applies localized titles, controls, accessibility labels, status text, and layout direction
    /// when the app's UI language changes (H11-37).
    func applyLocalization() {
        window?.title = ErrorFeedback.text("Attach Reproduction Materials…")
        let lang = ErrorFeedback.preferenceProvider().cachedUILanguage
        window?.contentView?.userInterfaceLayoutDirection = InterfaceLayoutDirection.appKit(for: lang)
        disclosureLabel.stringValue = ErrorFeedback.text("Choose a sample or the complete document. Contents and selected resources may be public on GitHub. Review them before attaching. Creating a ZIP does not upload it.")
        let selectedMode = mode.indexOfSelectedItem
        mode.removeAllItems()
        mode.addItems(withTitles: [ErrorFeedback.text("Failed fragment"), ErrorFeedback.text("Complete document")])
        mode.selectItem(at: max(0, min(selectedMode, 1)))
        chooseDocumentButton.title = ErrorFeedback.text("Choose Document…")
        restoreDocumentButton.title = ErrorFeedback.text("Restore Previous Document")
        switchAlternateSnapshotButton.title = ErrorFeedback.text("Switch Saved Draft")
        let hasPendingCleanup = !Self.pendingSiblingCleanupItems(for: draft.incident.id).isEmpty
        let retryTitleKey: String
        // R45 Host F-04: When readable drafts exist that require conflict resolution (`hasSpillConflict`),
        // prioritize "Resolve Drafts…" even when a separate damaged sibling is also protected on disk.
        if hasSpillConflict {
            retryTitleKey = "Resolve Drafts…"
        } else if hasProtectedUnreadableSpill {
            retryTitleKey = "Try Again"
        } else if hasPendingCleanup {
            retryTitleKey = "Retry Cleanup"
        } else {
            retryTitleKey = "Try Again"
        }
        retrySpillRestoreButton.title = ErrorFeedback.text(retryTitleKey)
        if let conflict = Self.unresolvedPreservedConflictsByIncident[draft.incident.id]?.last {
            let conflictTitle = conflict.isHidden ? "Save Preserved Copy…" : "Reveal Preserved Copy"
            preservedConflictButton.title = ErrorFeedback.text(conflictTitle)
        }
        dismissPreservedConflictButton.title = ErrorFeedback.text("Dismiss")
        updateSpillFailureDisclosure()
        refreshSpillRecoveryBannerText()
        includeSpillFailureDiagnosticsCheckbox.title = ErrorFeedback.text("Include diagnostics")
        reportSpillFailureButton.title = ErrorFeedback.text("Report This Problem")
        reviewSpillFailureButton.title = ErrorFeedback.text("Review Feedback…")
        source.setAccessibilityLabel(ErrorFeedback.text("Reproduction content"))
        include.title = ErrorFeedback.text("Include diagnostics")
        chooseResourcesButton.title = ErrorFeedback.text("Choose Referenced Resources…")
        removeResourcesButton.title = ErrorFeedback.text("Remove Resources")
        updateOperationFailureDisclosure()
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

    /// True when the incident has any tracked materials OR a closed in-memory preserved snapshot
    /// (including parent-notes-only copies) that must be cleaned up on eviction/discard (R60 H-F02).
    static func hasAnyTrackedMaterialOrPreservedState(for incidentID: UUID) -> Bool {
        hasUserEditedMaterials(for: incidentID)
            || preservedStates[incidentID] != nil
            || spillingEvictedStates[incidentID] != nil
    }

    /// Synchronizes an open OR closed in-memory materials snapshot immediately when its parent
    /// general report edits/clears notes, redacts diagnostics, or toggles diagnostics off, and
    /// retires a parent-only closed cache once cleared so cleared notes never resurrect on quit (H10-02, R60 H-F02, R61 H-F01).
    static func syncLiveParentDraftIncludingClosed(_ snapshot: IncidentDraft) {
        let id = snapshot.incident.id
        retained[id]?.sync(from: snapshot)
        guard var closed = preservedStates[id] else { return }
        let customDiagnostics = snapshot.userEditedDiagnostics ? snapshot.customDiagnostics : nil
        let changed: Bool
        if closed.allAlternates.isEmpty {
            var singleChanged = false
            if closed.notesCopiedFromParent || snapshot.textEditRevision >= closed.textEditRevision {
                let nextRev = max(closed.textEditRevision, snapshot.textEditRevision)
                if !utf8Equal(closed.notes, snapshot.notes) || closed.textEditRevision != nextRev || !closed.notesCopiedFromParent {
                    closed.notes = snapshot.notes
                    closed.textEditRevision = nextRev
                    closed.notesCopiedFromParent = true
                    singleChanged = true
                }
            }
            if snapshot.diagnosticsEditRevision >= closed.diagnosticsEditRevision {
                if closed.includeDiagnostics != snapshot.includeDiagnostics
                    || closed.diagnosticsEditRevision != snapshot.diagnosticsEditRevision
                    || closed.explicitDiagnosticsChoice != snapshot.explicitDiagnosticsChoice {
                    closed.includeDiagnostics = snapshot.includeDiagnostics
                    closed.diagnosticsEditRevision = snapshot.diagnosticsEditRevision
                    closed.explicitDiagnosticsChoice = snapshot.explicitDiagnosticsChoice
                    singleChanged = true
                }
            }
            if snapshot.diagnosticsContentRevision >= closed.diagnosticsContentRevision {
                if closed.diagnosticsContentRevision != snapshot.diagnosticsContentRevision
                    || closed.userEditedDiagnostics != snapshot.userEditedDiagnostics
                    || !utf8EqualOptional(closed.customDiagnostics, customDiagnostics) {
                    closed.diagnosticsContentRevision = snapshot.diagnosticsContentRevision
                    closed.userEditedDiagnostics = snapshot.userEditedDiagnostics
                    closed.customDiagnostics = customDiagnostics
                    singleChanged = true
                }
            }
            changed = singleChanged
        } else {
            // R61 H-F01: Route parent edits strictly to the owning snapshot (`liveParentOwnerSnapshotID`)
            // so editing parent A while closed with active alternate B never overwrites B's notes or
            // custom diagnostics, while keeping strictly newer explicit diagnostics privacy choices global.
            changed = applyParentOverlay(
                to: &closed,
                notes: snapshot.notes,
                notesEditRevision: snapshot.textEditRevision,
                includeDiagnostics: snapshot.includeDiagnostics,
                diagnosticsEditRevision: snapshot.diagnosticsEditRevision,
                diagnosticsContentRevision: snapshot.diagnosticsContentRevision,
                explicitDiagnosticsChoice: snapshot.explicitDiagnosticsChoice,
                userEditedDiagnostics: snapshot.userEditedDiagnostics,
                customDiagnostics: customDiagnostics
            )
        }
        if changed {
            closed.stateVersion = UUID()
        }
        let hasRemainingContent = !closed.sampleSlot.text.isEmpty
            || (closed.documentSlot.map { !$0.text.isEmpty || !$0.resources.isEmpty } ?? false)
            || (closed.previousDocumentSlot.map { !$0.text.isEmpty || !$0.resources.isEmpty } ?? false)
            || !closed.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || closed.userEditedDiagnostics
            || !closed.allAlternates.isEmpty
        if !hasRemainingContent && !incidentsWithSpillFiles.contains(id) && !hasProtectedSpill(for: id) {
            preservedStates.removeValue(forKey: id)
            durableClosedStateVersionByIncident.removeValue(forKey: id)
        } else {
            preservedStates[id] = closed
        }
    }

    /// Synchronizes an already-open materials window immediately when its parent general report edits
    /// notes, redacts diagnostics, or toggles diagnostics off (H10-02).
    static func syncLiveParentDraftIfOpen(_ snapshot: IncidentDraft) {
        syncLiveParentDraftIncludingClosed(snapshot)
    }

    private func currentPersistedEditFingerprint() -> PersistedEditFingerprint {
        let altParts = retainedAlternates.map { alt -> String in
            [
                alt.id.uuidString,
                String(alt.textEditRevision),
                String(alt.diagnosticsEditRevision),
                String(alt.diagnosticsContentRevision),
                alt.includeDiagnostics ? "1" : "0",
                alt.explicitDiagnosticsChoice ? "1" : "0",
                alt.userEditedDiagnostics ? "1" : "0",
                alt.notesCopiedFromParent ? "1" : "0",
                Self.textCoverageSignature(alt.notes),
                alt.customDiagnostics.map { Self.textCoverageSignature($0) } ?? "<nil>",
            ].joined(separator: "|")
        }.joined(separator: "\n")
        let ownerSig = (liveParentOwnerSnapshotID?.uuidString ?? "<nil>") + "\n" + altParts
        return PersistedEditFingerprint(
            resourceSelectionRevision: resourceSelectionRevision,
            includeDiagnostics: draft.includeDiagnostics,
            diagnosticsEditRevision: draft.diagnosticsEditRevision,
            diagnosticsContentRevision: draft.diagnosticsContentRevision,
            textEditRevision: draft.textEditRevision,
            alternatesAndOwnerSignature: Self.textCoverageSignature(ownerSig)
        )
    }

    private func currentLiveExportContentSignature() -> String {
        func slotSig(_ slot: MaterialSlot?) -> String {
            guard let slot else { return "<nil>" }
            let resourcesSig = slot.resources.map { $0.path }.sorted().joined(separator: ",")
            return Self.textCoverageSignature(
                "\(slot.text)\u{0}\(slot.displayName ?? "")\u{0}\(slot.provenance)\u{0}\(resourcesSig)"
            )
        }
        let altSigs = retainedAlternates.map { alt -> String in
            let parts = [
                slotSig(alt.sampleSlot),
                slotSig(alt.documentSlot),
                slotSig(alt.previousDocumentSlot),
                Self.textCoverageSignature(alt.notes),
                alt.includeDiagnostics ? "1" : "0",
                alt.customDiagnostics.map { Self.textCoverageSignature($0) } ?? "<nil>",
            ]
            return Self.textCoverageSignature(parts.joined(separator: "\u{0}"))
        }.sorted().joined(separator: "|")
        let parts = [
            slotSig(sampleSlot),
            slotSig(documentSlot),
            slotSig(previousDocumentSlot),
            Self.textCoverageSignature(draft.notes),
            draft.includeDiagnostics ? "1" : "0",
            draft.customDiagnostics.map { Self.textCoverageSignature($0) } ?? "<nil>",
            altSigs,
        ]
        return Self.textCoverageSignature(parts.joined(separator: "\u{0}"))
    }

    private func stableLiveExportStateSnapshot() -> PreservedMaterialState {
        commitCurrentEditorText()
        let sig = currentLiveExportContentSignature()
        if liveExportVersionSignature != sig {
            liveExportVersionSignature = sig
            liveExportVersionID = UUID()
        }
        return currentPreservedStateSnapshot(version: liveExportVersionID)
    }

    private func currentPreservedStateSnapshot(version: UUID = UUID()) -> PreservedMaterialState {
        commitCurrentEditorText()
        return PreservedMaterialState(
            stateVersion: version,
            activeSnapshotID: activeSnapshotID,
            liveParentOwnerSnapshotID: liveParentOwnerSnapshotID,
            sampleSlot: sampleSlot,
            documentSlot: documentSlot,
            previousDocumentSlot: previousDocumentSlot,
            activeModeIndex: activeModeIndex,
            includeDiagnostics: draft.includeDiagnostics,
            diagnosticsEditRevision: draft.diagnosticsEditRevision,
            diagnosticsContentRevision: draft.diagnosticsContentRevision,
            explicitDiagnosticsChoice: draft.explicitDiagnosticsChoice,
            userEditedDiagnostics: draft.userEditedDiagnostics,
            customDiagnostics: draft.customDiagnostics,
            notes: draft.notes,
            textEditRevision: draft.textEditRevision,
            notesCopiedFromParent: activeNotesCopiedFromParent,
            alternateSnapshot: retainedAlternates.first,
            additionalAlternates: Array(retainedAlternates.dropFirst())
        )
    }

    private static func storePreservedStateInMemory(_ state: PreservedMaterialState, for id: UUID) {
        let incomingBytes = state.approximateByteSize
        Self.durableClosedStateVersionByIncident.removeValue(forKey: id)
        Self.preservedStates.removeValue(forKey: id)
        Self.spillingEvictedStates.removeValue(forKey: id)
        Self.preservedOrder.removeAll { $0 == id }
        var existingBytes = Self.preservedStates.values.reduce(0) { $0 + $1.approximateByteSize }
        var evictedEntries: [(id: UUID, state: PreservedMaterialState)] = []
        while !Self.preservedOrder.isEmpty && (Self.preservedOrder.count >= Self.maxPreservedEntryCount || existingBytes + incomingBytes > Self.maxPreservedByteBudget) {
            let evictedID = Self.preservedOrder.removeFirst()
            if let removed = Self.preservedStates.removeValue(forKey: evictedID) {
                existingBytes -= removed.approximateByteSize
                evictedEntries.append((evictedID, removed))
            }
        }
        Self.preservedStates[id] = state
        Self.preservedOrder.append(id)

        // H17-06: Persist every evicted recoverable entry to disk via the tracked spill writer
        // BEFORE releasing it; if disk persistence fails, restore it to RAM so the sole copy is
        // never silently dropped when another report closes!
        guard !evictedEntries.isEmpty else { return }
        let dir = Self.spillDirectory
        let maxEntry = Self.maxSpillEntryBytes
        let maxTotal = Self.maxSpillTotalBytes
        let reader = Self.spillFileReaderForTesting
        let writer = Self.spillFileWriterForTesting
        let remover = Self.spillFileRemoverForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        for entry in evictedEntries {
            let evictedID = entry.id
            let evictedState = entry.state
            let protectedForEvicted = Self.protectedFilenames(for: evictedID)
            let requireExclusiveForEvicted = Self.hasUncertainInventory(for: evictedID)
            let redundancy = Self.captureQuotaRedundancySnapshot(
                writingIncidentID: evictedID,
                protectedIncidentFilenames: protectedForEvicted
            )
            Self.spillingEvictedStates[evictedID] = evictedState
            // R40 F-04: Do NOT insert `evictedID` into `incidentsWithSpillFiles` before the write
            // actually succeeds; otherwise a failed eviction restored to RAM stays excluded from
            // quit retries even after storage recovers!
            let pendingCleanupDebt = Self.pendingSiblingCleanupFilenames(for: evictedID)
            let arbiter = Self.beginSpillCommitArbiter(for: evictedID)
            let saveToken = Self.beginTrackedSpillSave(for: evictedID)
            let workerID = Self.enqueueSpillWork { _ in
                defer { Self.finishSpillCommitArbiter(arbiter) }
                let outcome = Self.writeSpillStateOnWorker(
                    evictedState,
                    for: evictedID,
                    protectedIncidentFilenames: protectedForEvicted,
                    allowedRetirableFilenames: [],
                    pendingCleanupDebtNames: pendingCleanupDebt,
                    requireExclusiveFreshDestination: requireExclusiveForEvicted,
                    commitArbiter: arbiter,
                    useExclusiveVersionedFilename: true,
                    dir: dir,
                    maxEntryBytes: maxEntry,
                    maxTotalBytes: maxTotal,
                    redundancy: redundancy,
                    reader: reader,
                    writer: writer,
                    remover: remover,
                    enumerator: enumerator
                )
                var wrote = false
                var failedRetirements: [PendingSiblingCleanupItem] = []
                var unexpectedSiblings: [String] = []
                if case .succeeded(_, _, _, let failed, let unexpected) = outcome {
                    wrote = true
                    failedRetirements = failed
                    unexpectedSiblings = unexpected
                }
                DispatchQueue.main.async {
                    let stillSameInFlight = (Self.spillingEvictedStates[evictedID]?.stateVersion == evictedState.stateVersion)
                    if stillSameInFlight {
                        Self.spillingEvictedStates.removeValue(forKey: evictedID)
                    }
                    if wrote {
                        Self.incidentsWithSpillFiles.insert(evictedID)
                        if !unexpectedSiblings.isEmpty {
                            var rec = Self.spillProtectionByIncident[evictedID] ?? SpillProtectionRecord()
                            rec.protectedFilenames.formUnion(unexpectedSiblings)
                            Self.spillProtectionByIncident[evictedID] = rec
                        }
                        Self.recordPendingSiblingCleanupItems(failedRetirements, for: evictedID)
                        Self.recordSpillSummary(
                            Self.spillSummary(for: evictedState),
                            for: evictedID,
                            mergeWithExisting: !protectedForEvicted.isEmpty || !unexpectedSiblings.isEmpty
                        )
                    } else if stillSameInFlight && Self.preservedStates[evictedID] == nil && Self.retained[evictedID] == nil {
                        // Disk spill failed: retain the sole copy back in RAM instead of losing it (H17-06).
                        Self.preservedStates[evictedID] = evictedState
                        Self.preservedOrder.removeAll { $0 == evictedID }
                        Self.preservedOrder.append(evictedID)
                    }
                    Self.finishTrackedSpillSave(saveToken, incidentID: evictedID, durableForLatestRevision: wrote)
                }
            }
            Self.attachWorkerID(workerID, to: arbiter)
        }
    }

    private static func scheduleRemoveSpecificSpillFilesAsync(for id: UUID, filenames: Set<String>, dir: URL) {
        guard !filenames.isEmpty else { return }
        let remover = Self.spillFileRemoverForTesting ?? { try FileManager.default.removeItem(at: $0) }
        Self.enqueueSpillWork { _ in
            for name in filenames where isSpillFilename(name, for: id) {
                try? remover(dir.appendingPathComponent(name))
            }
        }
    }

    /// Enforces the 24 MiB in-memory archive ceiling BEFORE inserting so a single oversized closed
    /// window (>24 MiB) never exceeds the byte budget OR evicts earlier recoverable drafts (H12-13).
    /// Unexamined disk spill slots (close before initial probe settles), previously persisted disk
    /// versions (`H24-04`), and protected unreadable/conflicting disk spills are NEVER deleted or
    /// overwritten (H13-01, H14-01, H15-04, H15-05, H16-01, H16-02).
    private func preserveSlotsAsyncOnClose() {
        let id = draft.incident.id
        if !hasCompletedInitialSpillProbe {
            if hasUserEditedLocalMaterials {
                let state = currentPreservedStateSnapshot()
                if state.approximateByteSize <= Self.maxPreservedByteBudget {
                    Self.storePreservedStateInMemory(state, for: id)
                }
            }
            return
        }
        let state = currentPreservedStateSnapshot()
        // H18-04 / H26-05: If an in-flight spill save (such as Keep Both merge) is already
        // persisting an equivalent snapshot (with its merged alternates) to disk, let that
        // tracked worker complete instead of writing a duplicate unmerged sibling file!
        if isSpillSaveInFlight,
           let pending = activeSpillSavePendingState,
           state.asConflictSnapshot().matchesContent(of: pending.asConflictSnapshot()) {
            return
        }
        let incomingBytes = state.approximateByteSize
        var extraProtected: Set<String> = []
        if hasProtectedUnreadableSpill || hasSpillConflict {
            extraProtected.insert(Self.primarySpillFilename(for: id))
        }
        let protectedForIncident = Self.protectedFilenames(for: id, extraProtected: extraProtected)
        let requireExclusive = hasUncertainSpillInventory || Self.hasUncertainInventory(for: id)
        let dir = Self.spillDirectory
        // H24-04, H25-08, H26-05, H26-18: Keep durable disk backing for EVERY previously adopted
        // on-disk version, missing backing divergence, AND dirty edits derived from protected disk
        // versions regardless of the 24 MiB RAM cache threshold!
        let mustPersistToDisk = incomingBytes > Self.maxPreservedByteBudget
            || adoptedBackingSpillOnDisk != nil
            || hasDirtyOriginFromProtectedDiskSpill
            || pendingMissingBackingFilename != nil
        if mustPersistToDisk {
            Self.preservedStates.removeValue(forKey: id)
            Self.preservedOrder.removeAll { $0 == id }
            let redundancy = Self.captureQuotaRedundancySnapshot(
                writingIncidentID: id,
                protectedIncidentFilenames: protectedForIncident
            )
            let maxEntry = Self.maxSpillEntryBytes
            let maxTotal = Self.maxSpillTotalBytes
            let reader = Self.spillFileReaderForTesting
            let writer = Self.spillFileWriterForTesting
            let remover = Self.spillFileRemoverForTesting
            let enumerator = Self.spillDirectoryEnumeratorForTesting
            let allowedRetirable: Set<String> = (protectedForIncident.isEmpty && !requireExclusive)
                ? Set([adoptedBackingSpillOnDisk?.filename].compactMap { $0 })
                : []
            var expectedRetirableIdentities: [String: RetirableSpillIdentity] = [:]
            if let adopted = adoptedBackingSpillOnDisk, allowedRetirable.contains(adopted.filename) {
                expectedRetirableIdentities[adopted.filename] = RetirableSpillIdentity(
                    stateVersion: adopted.state.stateVersion,
                    fileRevision: adopted.fileRevision
                )
            }
            let pendingCleanupDebt = Self.pendingSiblingCleanupFilenames(for: id)
            let arbiter = Self.beginSpillCommitArbiter(for: id)
            let saveToken = Self.beginTrackedSpillSave(for: id)
            let workerID = Self.enqueueSpillWork { _ in
                defer { Self.finishSpillCommitArbiter(arbiter) }
                let outcome = Self.writeSpillStateOnWorker(
                    state,
                    for: id,
                    protectedIncidentFilenames: protectedForIncident,
                    allowedRetirableFilenames: allowedRetirable,
                    expectedRetirableIdentities: expectedRetirableIdentities,
                    pendingCleanupDebtNames: pendingCleanupDebt,
                    requireExclusiveFreshDestination: requireExclusive,
                    commitArbiter: arbiter,
                    useExclusiveVersionedFilename: true,
                    dir: dir,
                    maxEntryBytes: maxEntry,
                    maxTotalBytes: maxTotal,
                    redundancy: redundancy,
                    reader: reader,
                    writer: writer,
                    remover: remover,
                    enumerator: enumerator
                )
                var wrote = false
                var failedRetirements: [PendingSiblingCleanupItem] = []
                var unexpectedSiblings: [String] = []
                if case .succeeded(_, _, _, let failed, let unexpected) = outcome {
                    wrote = true
                    failedRetirements = failed
                    unexpectedSiblings = unexpected
                }
                DispatchQueue.main.async {
                    if wrote {
                        Self.incidentsWithSpillFiles.insert(id)
                        if let writtenVer = state.stateVersion {
                            Self.durableClosedStateVersionByIncident[id] = writtenVer
                        }
                        if !unexpectedSiblings.isEmpty {
                            var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                            rec.protectedFilenames.formUnion(unexpectedSiblings)
                            Self.spillProtectionByIncident[id] = rec
                        }
                        Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                        Self.recordSpillSummary(
                            Self.spillSummary(for: state),
                            for: id,
                            mergeWithExisting: !protectedForIncident.isEmpty || !unexpectedSiblings.isEmpty || requireExclusive
                        )
                    }
                    Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: wrote)
                }
            }
            Self.attachWorkerID(workerID, to: arbiter)
            return
        }
        Self.storePreservedStateInMemory(state, for: id)
    }

    static func liveDraft(for id: UUID) -> IncidentDraft? {
        guard let controller = retained[id], !controller.isClosed else { return nil }
        return controller.draft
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

    /// H31-01: Create an isolated working copy of `incoming` so editing notes or toggling
    /// `Include diagnostics` inside the materials editor NEVER mutates an already-open
    /// `IncidentReportWindow`'s shared `IncidentDraft` before explicit handoff.
    private static func isolatedWorkingDraft(from incoming: IncidentDraft) -> IncidentDraft {
        let copy = IncidentDraft(incoming.incident)
        // F-09: Apply diagnostics inclusion BEFORE transferring notes via `adoptTransferredNotes`
        // so untouched auto-generated default summaries retain their marker and strip the app
        // version if the user later unchecks `Include diagnostics` in the materials editor!
        copy.includeDiagnostics = incoming.includeDiagnostics
        copy.adoptTransferredNotes(
            incoming.notes,
            isAutoGeneratedDefault: incoming.isUsingAutoGeneratedDefaultNotes,
            preserveExactText: true
        )
        copy.customDiagnostics = incoming.customDiagnostics
        copy.textEditRevision = incoming.textEditRevision
        copy.diagnosticsEditRevision = incoming.diagnosticsEditRevision
        copy.diagnosticsContentRevision = incoming.diagnosticsContentRevision
        copy.explicitDiagnosticsChoice = incoming.explicitDiagnosticsChoice
        copy.userEditedDiagnostics = incoming.userEditedDiagnostics
        copy.requiresDiagnosticsReview = incoming.requiresDiagnosticsReview
        copy.materialRevision = incoming.materialRevision
        copy.explicitMaterialSelection = incoming.explicitMaterialSelection
        copy.materialContext = incoming.materialContext
        copy.attachmentResources = incoming.attachmentResources
        copy.includeDocument = incoming.includeDocument
        copy.shareAttachment = incoming.shareAttachment
        copy.handoffMaterialUnavailableNotice = incoming.handoffMaterialUnavailableNotice
        copy.handoffMaterialUnavailableReason = incoming.handoffMaterialUnavailableReason
        return copy
    }

    init(_ incomingDraft: IncidentDraft) {
        let draft = Self.isolatedWorkingDraft(from: incomingDraft)
        self.draft = draft
        self.handoffRevision = draft.materialRevision
        let id = draft.incident.id
        if let liveToggle = Self.liveSessionDiagnosticsToggleByIncident[id],
           draft.explicitDiagnosticsChoice,
           draft.diagnosticsEditRevision >= liveToggle.revision,
           draft.includeDiagnostics == liveToggle.includeDiagnostics {
            self.sessionDiagnosticsToggleModified = true
        } else {
            self.sessionDiagnosticsToggleModified = false
        }
        let restoredFromMemory = Self.preservedStates[id] ?? Self.spillingEvictedStates[id]
        if let preserved = restoredFromMemory {
            self.activeSnapshotID = preserved.activeSnapshotID ?? preserved.stateVersion ?? UUID()
            self.liveParentOwnerSnapshotID = preserved.liveParentOwnerSnapshotID
                ?? (preserved.allAlternates.isEmpty ? self.activeSnapshotID : nil)
            self.sampleSlot = preserved.sampleSlot
            self.documentSlot = preserved.documentSlot
            self.previousDocumentSlot = preserved.previousDocumentSlot
            self.retainedAlternates = preserved.allAlternates
            self.activeModeIndex = preserved.activeModeIndex
            self.hasUserEditedLocalMaterials = true

            // R43 Host F-02 & F-03:
            // 1. Resolve ownership BEFORE merging notes/diagnostics content so reopening an
            //    independent alternate (e.g. A with D1 while C owns parent D2) restores A's own
            //    diagnostic text/revision/edited flag as a unit and merges parent D2 into owner C.
            // 2. Compare the incoming explicit global diagnostics choice against ALL saved
            //    revisions (active + every alternate) BEFORE seeding the working copy so a newer
            //    global opt-out propagates to every older alternate while preserving newer edits.
            let preRestoreMaxDiagEditRev = max(
                preserved.diagnosticsEditRevision,
                preserved.allAlternates.map(\.diagnosticsEditRevision).max() ?? 0
            )
            let parentHasNewerGlobalExplicitDiag = draft.explicitDiagnosticsChoice
                && draft.diagnosticsEditRevision > preRestoreMaxDiagEditRev
            let activeIsIndependentAlternate = !preserved.allAlternates.isEmpty
                && self.liveParentOwnerSnapshotID != nil
                && self.liveParentOwnerSnapshotID != self.activeSnapshotID

            if activeIsIndependentAlternate {
                if let ownerID = self.liveParentOwnerSnapshotID,
                   let ownerIdx = self.retainedAlternates.firstIndex(where: { $0.id == ownerID }) {
                    var ownerAlt = self.retainedAlternates[ownerIdx]
                    if draft.textEditRevision > ownerAlt.textEditRevision {
                        ownerAlt.notes = draft.notes
                        ownerAlt.textEditRevision = draft.textEditRevision
                        ownerAlt.notesCopiedFromParent = true
                    }
                    if draft.diagnosticsContentRevision > ownerAlt.diagnosticsContentRevision {
                        ownerAlt.customDiagnostics = draft.customDiagnostics
                        ownerAlt.diagnosticsContentRevision = draft.diagnosticsContentRevision
                        ownerAlt.userEditedDiagnostics = draft.userEditedDiagnostics
                    } else if draft.userEditedDiagnostics && draft.diagnosticsContentRevision >= ownerAlt.diagnosticsContentRevision {
                        ownerAlt.userEditedDiagnostics = true
                    }
                    if draft.diagnosticsEditRevision > ownerAlt.diagnosticsEditRevision {
                        ownerAlt.includeDiagnostics = draft.includeDiagnostics
                        ownerAlt.diagnosticsEditRevision = draft.diagnosticsEditRevision
                        ownerAlt.explicitDiagnosticsChoice = ownerAlt.explicitDiagnosticsChoice || draft.explicitDiagnosticsChoice
                    }
                    self.retainedAlternates[ownerIdx] = ownerAlt
                }
                draft.customDiagnostics = preserved.customDiagnostics
                draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
                draft.userEditedDiagnostics = preserved.userEditedDiagnostics
                draft.restoreNotes(preserved.notes)
                draft.textEditRevision = preserved.textEditRevision
                self.activeNotesCopiedFromParent = preserved.notesCopiedFromParent
            } else {
                if preserved.diagnosticsContentRevision > draft.diagnosticsContentRevision {
                    draft.customDiagnostics = preserved.customDiagnostics
                    draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
                    draft.userEditedDiagnostics = preserved.userEditedDiagnostics
                } else if preserved.userEditedDiagnostics && preserved.diagnosticsContentRevision == draft.diagnosticsContentRevision {
                    draft.userEditedDiagnostics = true
                }
                if preserved.textEditRevision > draft.textEditRevision {
                    draft.restoreNotes(preserved.notes)
                    draft.textEditRevision = preserved.textEditRevision
                    self.activeNotesCopiedFromParent = preserved.notesCopiedFromParent
                } else {
                    self.activeNotesCopiedFromParent = true
                }
            }

            if parentHasNewerGlobalExplicitDiag {
                for idx in self.retainedAlternates.indices where self.retainedAlternates[idx].diagnosticsEditRevision < draft.diagnosticsEditRevision {
                    self.retainedAlternates[idx].includeDiagnostics = draft.includeDiagnostics
                    self.retainedAlternates[idx].diagnosticsEditRevision = draft.diagnosticsEditRevision
                    self.retainedAlternates[idx].explicitDiagnosticsChoice = true
                }
                self.sessionDiagnosticsToggleModified = true
                Self.recordLiveSessionDiagnosticsToggle(
                    for: id,
                    includeDiagnostics: draft.includeDiagnostics,
                    revision: draft.diagnosticsEditRevision
                )
            } else if activeIsIndependentAlternate || preserved.diagnosticsEditRevision > draft.diagnosticsEditRevision {
                draft.includeDiagnostics = preserved.includeDiagnostics
                draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
                draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
            }
        } else {
            self.liveParentOwnerSnapshotID = self.activeSnapshotID
            // H-12: Preserve explicit format, window scope, line offset, unknown-line state,
            // provenance, and display name for transferred Quick Look fragments while keeping
            // full Markdown defaults for independent pasted samples.
            if let ctx = draft.materialContext, let transferredSample = ctx.sample {
                let sampleFormat = ctx.sourceFormat ?? FeedbackDocumentFormat.infer(from: ctx.originalURL, displayName: ctx.displayName)
                let sampleProvenance = ctx.provenance.isEmpty ? "user-edited-sample" : ctx.provenance
                let sampleDisplayName = ctx.displayName ?? "sample.\(sampleFormat.fileExtension)"
                self.sampleSlot = MaterialSlot(
                    text: transferredSample,
                    originalURL: nil,
                    provenance: sampleProvenance,
                    displayName: sampleDisplayName,
                    resources: [],
                    sourceFormat: sampleFormat,
                    windowScope: ctx.windowScope ?? .full,
                    startLineOffset: ctx.startLineOffset,
                    startLineUnknown: ctx.startLineUnknown
                )
            } else {
                self.sampleSlot = MaterialSlot(
                    text: "",
                    originalURL: nil,
                    provenance: "user-edited-sample",
                    displayName: "sample.md",
                    resources: [],
                    sourceFormat: .markdown,
                    windowScope: .full,
                    startLineOffset: 0,
                    startLineUnknown: false
                )
            }
            if let doc = draft.materialContext?.document {
                let ctx = draft.materialContext
                self.documentSlot = MaterialSlot(
                    text: doc,
                    originalURL: ctx?.originalURL,
                    provenance: ctx?.provenance ?? "captured-render-input",
                    displayName: ctx?.displayName ?? ctx?.originalURL?.lastPathComponent ?? "document.md",
                    resources: draft.attachmentResources,
                    sourceFormat: ctx?.sourceFormat ?? FeedbackDocumentFormat.infer(from: ctx?.originalURL, displayName: ctx?.displayName),
                    windowScope: ctx?.windowScope ?? .full,
                    startLineOffset: ctx?.startLineOffset ?? 0,
                    startLineUnknown: ctx?.startLineUnknown ?? false
                )
                self.activeModeIndex = (ctx?.mode == "sample") ? 0 : 1
            } else {
                self.documentSlot = nil
                self.activeModeIndex = 0
            }
            self.retainedAlternates = []
        }

        // Reconcile immediately with independent cross-lifetime spill protection so reopening a
        // RAM-restored fallback NEVER drops protection on an unreadable/conflicting disk spill (H15-04).
        if let record = Self.spillProtectionByIncident[id], !record.protectedFilenames.isEmpty {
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
        FeedbackPanelStyle.stylePrimaryButton(preservedConflictButton)
        preservedConflictButton.target = self
        preservedConflictButton.action = #selector(activatePreservedConflictRecovery)
        preservedConflictButton.isHidden = true
        FeedbackPanelStyle.styleSecondaryButton(dismissPreservedConflictButton)
        dismissPreservedConflictButton.target = self
        dismissPreservedConflictButton.action = #selector(dismissActivePreservedConflict)
        preservedConflictStack.orientation = .horizontal
        preservedConflictStack.spacing = 8
        preservedConflictStack.addArrangedSubview(preservedConflictButton)
        preservedConflictStack.addArrangedSubview(dismissPreservedConflictButton)
        preservedConflictStack.isHidden = true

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
        stack.addArrangedSubview(preservedConflictStack)
        syncPreservedConflictVisibility()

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

    /// H33-20: Single centralized visibility transition for Switch Saved Draft so its prior
    /// hidden state is captured BEFORE unhiding and the NSAccessibility announcement fires
    /// reliably once when the first alternate becomes available.
    private func syncSwitchAlternateSnapshotVisibilityAndAnnounce() {
        let wasHidden = switchAlternateSnapshotButton.isHidden
        let shouldHide = retainedAlternates.isEmpty
        switchAlternateSnapshotButton.isHidden = shouldHide
        switchAlternateSnapshotButton.isEnabled = !isSpillRestoreInFlight && !isSpillSaveInFlight && !shouldHide
        if wasHidden && !shouldHide {
            // H22-36 & H33-20: Announce newly available saved draft versions when Switch Saved Draft appears.
            let announcement = ErrorFeedback.text("Switch Saved Draft")
            let userInfo: [NSAccessibility.NotificationUserInfoKey: Any] = [
                .announcement: announcement,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
            let target: Any = window ?? switchAlternateSnapshotButton
            Self.accessibilityNotificationObserverForTesting?(target, .announcementRequested, userInfo)
            NSAccessibility.post(element: target, notification: .announcementRequested, userInfo: userInfo)
        }
    }

    private func syncSpillRecoveryVisibility() {
        syncSwitchAlternateSnapshotVisibilityAndAnnounce()
        let hasPendingCleanup = !Self.pendingSiblingCleanupItems(for: draft.incident.id).isEmpty
        let visible = hasProtectedUnreadableSpill || hasSpillConflict || hasPendingCleanup
        spillRecoveryBanner?.isHidden = !visible
        retrySpillRestoreButton.isHidden = !visible
        let retryTitleKey: String
        // R45 Host F-04: When readable drafts exist that require conflict resolution (`hasSpillConflict`),
        // prioritize "Resolve Drafts…" even when a separate damaged sibling is also protected on disk.
        if hasSpillConflict {
            retryTitleKey = "Resolve Drafts…"
        } else if hasProtectedUnreadableSpill {
            retryTitleKey = "Try Again"
        } else if hasPendingCleanup {
            retryTitleKey = "Retry Cleanup"
        } else {
            retryTitleKey = "Try Again"
        }
        retrySpillRestoreButton.title = ErrorFeedback.text(retryTitleKey)
        if let conflict = Self.unresolvedPreservedConflictsByIncident[draft.incident.id]?.last {
            let conflictTitle = conflict.isHidden ? "Save Preserved Copy…" : "Reveal Preserved Copy"
            preservedConflictButton.title = ErrorFeedback.text(conflictTitle)
        }
        let hasIncident = (spillRecoveryIncident != nil)
        spillRecoveryDisclosureLabel.isHidden = !hasIncident
        includeSpillFailureDiagnosticsCheckbox.isHidden = !hasIncident
        reportSpillFailureButton.isHidden = !hasIncident
        reviewSpillFailureButton.isHidden = !hasIncident
        if hasIncident {
            updateSpillFailureDisclosure()
        }
        if visible {
            spillRecoveryBanner?.applyTone(hasProtectedUnreadableSpill ? .error : .warning)
        }
    }

    private func presentPendingSiblingCleanupRecoveryIfNeeded() {
        let items = Self.pendingSiblingCleanupItems(for: draft.incident.id)
        guard !items.isEmpty else { return }
        if !hasProtectedUnreadableSpill && !hasSpillConflict {
            let incident = ErrorFeedback.capture(.fileRead, reason: .operationFailed, stage: "material-spill-cleanup", useCachedPreferences: true)
            spillRecoveryIncident = incident
            let d = IncidentDraft(incident)
            d.includeDocument = false
            d.materialContext = nil
            d.includeDiagnostics = (includeSpillFailureDiagnosticsCheckbox.state == .on)
            spillRecoveryDraft = d
            spillRecoveryMessageKey = nil
            spillConflictBannerState = .pendingCleanup(count: items.count)
            refreshSpillRecoveryBannerText()
        }
        syncSpillRecoveryVisibility()
    }

    private func refreshAfterPendingSiblingCleanupAttempt(allRemoved: Bool) {
        if allRemoved {
            if case .pendingCleanup = spillConflictBannerState {
                spillConflictBannerState = nil
                spillRecoveryIncident = nil
                spillRecoveryDraft = nil
                spillRecoveryMessageKey = nil
            }
            setStatus(.key("Removed superseded local draft files.", tone: .success))
        } else {
            presentPendingSiblingCleanupRecoveryIfNeeded()
            setStatus(.key("Your latest draft was saved, but an older temporary copy could not be removed from disk. Retry cleanup when ready.", tone: .warning))
        }
        syncSpillRecoveryVisibility()
        updateActionAvailability()
    }

    private func presentUnreadableSpillRecovery(error: Error?, isScanFailure: Bool = false) {
        hadPriorUnreadableSpillFailure = true
        // R41 F-03: Preserve the initial pre-edit baseline across repeated failed retries so a
        // second failed read never resets the baseline to post-edit text and overwrites local edits.
        if materialEditFingerprintAtConflictOrUnreadable == nil {
            materialEditFingerprintAtConflictOrUnreadable = currentPersistedEditFingerprint()
        }
        if hasUserEditedLocalMaterials {
            hasLocalEditsDuringUnreadableOrConflict = true
        }
        let incident = ErrorFeedback.capture(.fileRead, error: error, stage: isScanFailure ? "material-spill-scan" : "material-spill-restore", useCachedPreferences: true)
        spillRecoveryIncident = incident
        let d = IncidentDraft(incident)
        d.includeDocument = false
        d.materialContext = nil
        d.includeDiagnostics = (includeSpillFailureDiagnosticsCheckbox.state == .on)
        spillRecoveryDraft = d
        // R41 F-14: Distinguish directory scan failure from unreadable saved files, omit unavailable
        // Discard actions, and accurately report that existing files were preserved untouched.
        let key = isScanFailure
            ? "Could not check saved reproduction drafts on disk. Any existing saved files were left untouched. Try again or report this problem."
            : "Could not read previously saved reproduction drafts on disk. Existing files were left untouched. Try again or report this problem."
        spillRecoveryMessageKey = key
        spillConflictBannerState = isScanFailure ? .scanFailed : .unreadableData
        refreshSpillRecoveryBannerText()
        syncSpillRecoveryVisibility()
    }

    private func refreshSpillRecoveryBannerText() {
        switch spillConflictBannerState {
        case .scanFailed:
            spillRecoveryLabel.stringValue = ErrorFeedback.text("Could not check saved reproduction drafts on disk. Any existing saved files were left untouched. Try again or report this problem.")
        case .unreadableData:
            spillRecoveryLabel.stringValue = ErrorFeedback.text("Could not read previously saved reproduction drafts on disk. Existing files were left untouched. Try again or report this problem.")
        case .conflict(let diskCount, let hasUnsavedLocalEdit):
            if diskCount <= 1 && hasUnsavedLocalEdit {
                spillRecoveryLabel.stringValue = ErrorFeedback.text("A saved draft on disk differs from your unsaved edits in this window. Choose Resolve Drafts… to keep both or select a version.")
            } else if hasUnsavedLocalEdit {
                spillRecoveryLabel.stringValue = String(
                    format: ErrorFeedback.text("%d saved draft versions exist on disk alongside your unsaved edits in this window. Choose Resolve Drafts… to keep both or select a version."),
                    diskCount
                )
            } else {
                spillRecoveryLabel.stringValue = String(
                    format: ErrorFeedback.text("%d saved draft versions exist on disk. Choose Resolve Drafts… to keep both or select a version."),
                    diskCount
                )
            }
        case .pendingCleanup:
            spillRecoveryLabel.stringValue = ErrorFeedback.text("Your latest draft was saved, but an older temporary copy could not be removed from disk. Retry cleanup when ready.")
        case nil:
            if let msgKey = spillRecoveryMessageKey {
                spillRecoveryLabel.stringValue = ErrorFeedback.text(msgKey)
            }
        }
    }

    private func presentConflictSpillRecovery(diskCount: Int, hasUnsavedLocalEdit: Bool) {
        if !hasUnsavedLocalEdit {
            materialEditFingerprintAtConflictOrUnreadable = currentPersistedEditFingerprint()
        }
        spillRecoveryMessageKey = nil
        spillConflictBannerState = .conflict(diskCount: diskCount, hasUnsavedLocalEdit: hasUnsavedLocalEdit)
        refreshSpillRecoveryBannerText()
        syncSpillRecoveryVisibility()
    }

    /// Chooses accurate localized informative copy for the Resolve Drafts confirmation dialog
    /// based on the observed disk version count, whether genuine local edits exist, and whether an
    /// unreadable-spill failure actually happened earlier in this session (H35-13).
    internal static func spillRestoreConflictInformativeKey(
        diskCount: Int,
        hasActualLocalEdits: Bool,
        hadPriorUnreadableFailure: Bool
    ) -> String {
        if hadPriorUnreadableFailure && hasActualLocalEdits {
            return "You edited the current draft while the earlier oversized copy was unreadable. Keep both versions, replace with the restored copy, or keep your current edits."
        }
        if diskCount >= 2 {
            return hasActualLocalEdits
                ? "Multiple saved versions of this draft exist on disk and you also have unsaved local edits. Keep both versions, replace with a saved version, or keep your current edits."
                : "Multiple saved versions of this draft exist on disk. Keep both versions, choose a saved version to restore, or keep what is currently shown."
        }
        return "A saved version of this draft exists on disk and differs from your current edits. Keep both versions, replace with the restored copy, or keep your current edits."
    }

    /// Unified close-resume routine shared by initial spill probe, spill retry, async document
    /// choose, and async resource validation so deferred closes never stall with a busy banner
    /// AND never dismiss a resumed editing session (H17-05, H17-32, H22-42).
    private func resumePendingCloseIfReady(canCloseWithoutBlockingPrompt: Bool = true) {
        guard pendingCloseAfterBusyOperation else { return }
        guard !isClosed,
              !isSpillRestoreInFlight,
              hasCompletedInitialSpillProbe,
              !isChoosingDocument,
              !isValidatingResources,
              !isSpillSaveInFlight else {
            return
        }
        let fingerprintMatches = (pendingCloseFingerprint == nil || pendingCloseFingerprint == currentPersistedEditFingerprint())
        let targetWindow = pendingCloseWindow ?? window
        pendingCloseAfterBusyOperation = false
        pendingCloseWindow = nil
        pendingCloseFingerprint = nil
        pendingCloseOwnerValidationRevision = nil
        if currentStatusKind == .preparingDocument {
            setStatus(.none)
        }
        guard fingerprintMatches,
              canCloseWithoutBlockingPrompt,
              lastFailureIncident == nil,
              !hasProtectedUnreadableSpill,
              !hasSpillConflict,
              let targetWindow else {
            return
        }
        targetWindow.performClose(nil)
    }

    private func cancelPendingCloseLeavingWindowOpen() {
        guard pendingCloseAfterBusyOperation else { return }
        pendingCloseAfterBusyOperation = false
        pendingCloseWindow = nil
        pendingCloseFingerprint = nil
        pendingCloseOwnerValidationRevision = nil
        if currentStatusKind == .preparingDocument {
            setStatus(.none)
        }
    }

    private static func maxPersistedEditRevision(in state: PreservedMaterialState) -> UInt64 {
        var maxRev = max(state.diagnosticsEditRevision, max(state.diagnosticsContentRevision, state.textEditRevision))
        for alt in state.allAlternates {
            maxRev = max(maxRev, max(alt.diagnosticsEditRevision, max(alt.diagnosticsContentRevision, alt.textEditRevision)))
        }
        return maxRev
    }

    private func adoptLoadedSpillState(
        _ preserved: PreservedMaterialState,
        preserveLiveDiagToggle: Bool = false,
        preserveLiveDiagContent: Bool = false,
        preserveLiveNotes: Bool = false,
        replaceProvisionalMetadata: Bool = false,
        markAsProvisional: Bool = false,
        deferCompletionForDamagedSibling: Bool = false
    ) {
        let id = draft.incident.id
        ErrorFeedback.rebaseEditRevision(for: id, atLeast: Self.maxPersistedEditRevision(in: preserved))
        activeSnapshotID = preserved.activeSnapshotID ?? preserved.stateVersion ?? UUID()
        liveParentOwnerSnapshotID = preserved.liveParentOwnerSnapshotID
            ?? (preserved.allAlternates.isEmpty ? activeSnapshotID : nil)
        sampleSlot = preserved.sampleSlot
        documentSlot = preserved.documentSlot
        previousDocumentSlot = preserved.previousDocumentSlot
        retainedAlternates = preserved.allAlternates
        activeModeIndex = preserved.activeModeIndex
        hasUserEditedLocalMaterials = true

        // R41 F-08: When restoring a rotated Keep Both file where a retained alternate A owns the
        // live parent while active view B is displayed in the materials editor, restore B's exact
        // `notesCopiedFromParent` and keep B's editor fields separate from owner A!
        let parentOwnerAltIndex: Int? = {
            guard let ownerID = liveParentOwnerSnapshotID, ownerID != activeSnapshotID else { return nil }
            return retainedAlternates.firstIndex(where: { $0.id == ownerID })
        }()

        let liveParent = replaceProvisionalMetadata
            ? (liveParentDraftProvider ?? ErrorFeedback.liveGeneralDraftSnapshotProvider)?(id)
            : nil
        let diagToggleBaseline = max(maxScannedRevisionAtProvisionalConflict, provisionalDiagToggleRevision ?? 0)
        let diagContentBaseline = max(maxScannedRevisionAtProvisionalConflict, provisionalDiagContentRevision ?? 0)
        let notesBaseline = max(maxScannedRevisionAtProvisionalConflict, provisionalNotesRevision ?? 0)
        let parentHasPostProbeDiagToggleEdit = replaceProvisionalMetadata
            && (liveParent?.diagnosticsEditRevision ?? 0) > diagToggleBaseline
        let parentHasPostProbeDiagContentEdit = replaceProvisionalMetadata
            && (liveParent?.diagnosticsContentRevision ?? 0) > diagContentBaseline
        let parentHasPostProbeNotesEdit = replaceProvisionalMetadata
            && (liveParent?.textEditRevision ?? 0) > notesBaseline

        if let ownerIdx = parentOwnerAltIndex {
            // Active view B is a distinct alternate: restore B's exact fields & copy flag verbatim.
            activeNotesCopiedFromParent = preserved.notesCopiedFromParent
            draft.restoreNotes(preserved.notes)
            draft.textEditRevision = preserved.textEditRevision
            draft.customDiagnostics = preserved.customDiagnostics
            draft.userEditedDiagnostics = preserved.userEditedDiagnostics
            draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
            if preserveLiveDiagToggle || sessionDiagnosticsToggleModified {
                draft.diagnosticsEditRevision = max(draft.diagnosticsEditRevision, ErrorFeedback.nextEditRevision(for: id))
                provisionalDiagToggleRevision = nil
            } else if parentHasPostProbeDiagToggleEdit, let liveParent {
                draft.includeDiagnostics = liveParent.includeDiagnostics
                draft.diagnosticsEditRevision = liveParent.diagnosticsEditRevision
                draft.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice || liveParent.explicitDiagnosticsChoice
                provisionalDiagToggleRevision = nil
            } else {
                draft.includeDiagnostics = preserved.includeDiagnostics
                draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
                draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
            }
            // Route any post-probe live parent edits strictly to recorded owner A.
            var ownerSnap = retainedAlternates[ownerIdx]
            if parentHasPostProbeNotesEdit, let liveParent {
                ownerSnap.notes = liveParent.notes
                ownerSnap.textEditRevision = liveParent.textEditRevision
                ownerSnap.notesCopiedFromParent = true
            }
            if parentHasPostProbeDiagContentEdit, let liveParent {
                ownerSnap.customDiagnostics = liveParent.customDiagnostics
                ownerSnap.diagnosticsContentRevision = liveParent.diagnosticsContentRevision
                ownerSnap.userEditedDiagnostics = liveParent.userEditedDiagnostics
            }
            if parentHasPostProbeDiagToggleEdit, let liveParent {
                ownerSnap.includeDiagnostics = liveParent.includeDiagnostics
                ownerSnap.diagnosticsEditRevision = liveParent.diagnosticsEditRevision
                ownerSnap.explicitDiagnosticsChoice = ownerSnap.explicitDiagnosticsChoice || liveParent.explicitDiagnosticsChoice
            } else if preserveLiveDiagToggle || sessionDiagnosticsToggleModified {
                ownerSnap.includeDiagnostics = draft.includeDiagnostics
                ownerSnap.diagnosticsEditRevision = max(ownerSnap.diagnosticsEditRevision, draft.diagnosticsEditRevision)
                ownerSnap.explicitDiagnosticsChoice = true
            }
            retainedAlternates[ownerIdx] = ownerSnap
        } else {
            let shouldReplaceDiagToggle = replaceProvisionalMetadata
                && !sessionDiagnosticsToggleModified
                && !parentHasPostProbeDiagToggleEdit
                && ((provisionalDiagToggleRevision != nil && provisionalDiagToggleRevision == draft.diagnosticsEditRevision)
                    || draft.diagnosticsEditRevision <= maxScannedRevisionAtProvisionalConflict)
            if preserveLiveDiagToggle || sessionDiagnosticsToggleModified {
                draft.diagnosticsEditRevision = max(draft.diagnosticsEditRevision, ErrorFeedback.nextEditRevision(for: id))
                provisionalDiagToggleRevision = nil
            } else if parentHasPostProbeDiagToggleEdit, let liveParent {
                draft.includeDiagnostics = liveParent.includeDiagnostics
                draft.diagnosticsEditRevision = liveParent.diagnosticsEditRevision
                draft.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice || liveParent.explicitDiagnosticsChoice
                provisionalDiagToggleRevision = nil
            } else if preserved.diagnosticsEditRevision > draft.diagnosticsEditRevision || shouldReplaceDiagToggle {
                draft.includeDiagnostics = preserved.includeDiagnostics
                if replaceProvisionalMetadata {
                    // H35-04 & H28-11: Commit explicit Resolve Drafts selection with a fresh revision
                    // above the scanned maximum so parent & ZIP preparation never reinstate an older
                    // provisional preview, while retaining `provisionalDiagToggleRevision` so a second
                    // Resolve Drafts selection can still switch cleanly to another version!
                    draft.diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: id)
                    draft.explicitDiagnosticsChoice = true
                    provisionalDiagToggleRevision = draft.diagnosticsEditRevision
                } else {
                    draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
                    draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
                    if markAsProvisional {
                        provisionalDiagToggleRevision = draft.diagnosticsEditRevision
                    }
                }
            }

            let shouldReplaceDiagContent = replaceProvisionalMetadata
                && !parentHasPostProbeDiagContentEdit
                && ((provisionalDiagContentRevision != nil && provisionalDiagContentRevision == draft.diagnosticsContentRevision)
                    || draft.diagnosticsContentRevision <= maxScannedRevisionAtProvisionalConflict)
            if preserveLiveDiagContent {
                draft.diagnosticsContentRevision = max(draft.diagnosticsContentRevision, ErrorFeedback.nextEditRevision(for: id))
                provisionalDiagContentRevision = nil
            } else if parentHasPostProbeDiagContentEdit, let liveParent {
                draft.customDiagnostics = liveParent.customDiagnostics
                draft.diagnosticsContentRevision = liveParent.diagnosticsContentRevision
                draft.userEditedDiagnostics = liveParent.userEditedDiagnostics
                provisionalDiagContentRevision = nil
            } else if preserved.diagnosticsContentRevision > draft.diagnosticsContentRevision || shouldReplaceDiagContent {
                draft.customDiagnostics = preserved.customDiagnostics
                draft.userEditedDiagnostics = preserved.userEditedDiagnostics
                if replaceProvisionalMetadata {
                    draft.diagnosticsContentRevision = ErrorFeedback.nextEditRevision(for: id)
                    provisionalDiagContentRevision = draft.diagnosticsContentRevision
                } else {
                    draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
                    if markAsProvisional {
                        provisionalDiagContentRevision = draft.diagnosticsContentRevision
                    }
                }
            }

            let shouldReplaceNotes = replaceProvisionalMetadata
                && !parentHasPostProbeNotesEdit
                && ((provisionalNotesRevision != nil && provisionalNotesRevision == draft.textEditRevision)
                    || draft.textEditRevision <= maxScannedRevisionAtProvisionalConflict)
            if preserveLiveNotes {
                draft.textEditRevision = max(draft.textEditRevision, ErrorFeedback.nextEditRevision(for: id))
                provisionalNotesRevision = nil
                activeNotesCopiedFromParent = true
            } else if parentHasPostProbeNotesEdit, let liveParent {
                draft.restoreNotes(liveParent.notes)
                draft.textEditRevision = liveParent.textEditRevision
                provisionalNotesRevision = nil
                activeNotesCopiedFromParent = true
            } else if preserved.textEditRevision > draft.textEditRevision || shouldReplaceNotes {
                draft.restoreNotes(preserved.notes)
                activeNotesCopiedFromParent = preserved.notesCopiedFromParent
                if replaceProvisionalMetadata {
                    draft.textEditRevision = ErrorFeedback.nextEditRevision(for: id)
                    provisionalNotesRevision = draft.textEditRevision
                } else {
                    draft.textEditRevision = preserved.textEditRevision
                    if markAsProvisional {
                        provisionalNotesRevision = draft.textEditRevision
                    }
                }
            } else {
                activeNotesCopiedFromParent = preserved.notesCopiedFromParent
            }
        }

        mode.selectItem(at: activeModeIndex)
        include.state = draft.includeDiagnostics ? .on : .off
        source.string = activeSlot?.text ?? ""
        pendingMissingBackingFilename = nil
        Self.closedVerifiedBackingByIncident.removeValue(forKey: id)
        // Advance revision and invalidate any in-flight or displayed ZIP on adoption so an older
        // initial-sample archive can never stay associated with newly restored text (H16-14).
        resourceSelectionRevision &+= 1
        invalidatePendingZIP(clearStatusMessage: false)
        updateFiles()
        updateActionAvailability()
        // H32-02, H35-04 & R41 F-08: Synchronize confirmed recovered notes/diagnostics back to the
        // parent report window using the RECORDED OWNER snapshot (A), keeping active alternate B
        // separate in the materials window, and keeping provisional previews strictly local!
        if !markAsProvisional {
            let parentSyncDraft: IncidentDraft
            if let ownerIdx = parentOwnerAltIndex {
                let ownerSnap = retainedAlternates[ownerIdx]
                let ownerDraft = IncidentDraft(draft.incident)
                ownerDraft.restoreNotes(ownerSnap.notes)
                ownerDraft.textEditRevision = ownerSnap.textEditRevision
                ownerDraft.includeDiagnostics = ownerSnap.includeDiagnostics
                ownerDraft.diagnosticsEditRevision = ownerSnap.diagnosticsEditRevision
                ownerDraft.explicitDiagnosticsChoice = ownerSnap.explicitDiagnosticsChoice
                ownerDraft.customDiagnostics = ownerSnap.customDiagnostics
                ownerDraft.diagnosticsContentRevision = ownerSnap.diagnosticsContentRevision
                ownerDraft.userEditedDiagnostics = ownerSnap.userEditedDiagnostics
                parentSyncDraft = ownerDraft
            } else {
                parentSyncDraft = draft
            }
            GeneralFeedbackDraftStore.shared.adoptRecoveredMaterialMetadataIfUnedited(
                from: parentSyncDraft,
                deferCompletionForDamagedSibling: deferCompletionForDamagedSibling
            )
        }
    }

    /// Schedules bounded background revision capture when a timed-out/thawed spill arbiter committed
    /// without a pre-captured `FileRevisionSnapshot` (e.g., custom test writer), keeping main-thread
    /// transitions 100% free of synchronous `lstat` (H26-20).
    private func scheduleBackgroundBackingRevisionRefresh(for url: URL, expectedOpToken: UInt64) {
        let filename = url.lastPathComponent
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let rev = PrivateFileWriter.lstatRevision(at: url)
            DispatchQueue.main.async {
                guard let self,
                      !self.isClosed,
                      self.spillSaveOperationToken == expectedOpToken,
                      let backing = self.adoptedBackingSpillOnDisk,
                      backing.filename == filename,
                      backing.fileRevision == nil else { return }
                self.adoptedBackingSpillOnDisk = (
                    filename: backing.filename,
                    state: backing.state,
                    fileRevision: rev
                )
            }
        }
    }

    private func startAsyncSpillProbe(initialHadMemoryState: Bool) {
        let id = draft.incident.id
        let dir = Self.spillDirectory
        let maxTotal = Self.maxSpillTotalBytes
        let reader = Self.spillFileReaderForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        spillRestoreToken &+= 1
        let capturedToken = spillRestoreToken
        // H22-44 & H24-09: Capture FULL persisted edit fingerprint and track whether we opened
        // with an unresolved local snapshot across probe timeouts!
        let fingerprintAtProbeStart = currentPersistedEditFingerprint()
        hasUnresolvedLocalSnapshotFromOpen = initialHadMemoryState
        isSpillRestoreInFlight = true
        hasCompletedInitialSpillProbe = false
        updateActionAvailability()
        activeSpillProbeWatchdog?.cancel()
        let probeWatchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.spillRestoreToken == capturedToken, self.isSpillRestoreInFlight else { return }
            // H22-41, H24-09, H24-16: Fence stalled probe, preserve unresolved local snapshot flag
            // across timeouts so retry still checks conflict confirmation, and rotate ONLY the
            // affected worker queue!
            self.spillRestoreToken &+= 1
            self.isSpillRestoreInFlight = false
            self.hasCompletedInitialSpillProbe = true
            self.hasProtectedUnreadableSpill = true
            self.hasUncertainSpillInventory = true
            let currentFP = self.currentPersistedEditFingerprint()
            if initialHadMemoryState || currentFP != fingerprintAtProbeStart {
                self.hasUnresolvedLocalSnapshotFromOpen = true
                self.hasDirtyOriginFromProtectedDiskSpill = true
            }
            self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
            if self.hasUnresolvedLocalSnapshotFromOpen {
                self.resourceSelectionRevision &+= 1
            }
            var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
            rec.hasUncertainDirectoryInventory = true
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            rec.lastError = timeoutErr
            Self.spillProtectionByIncident[id] = rec
            Self.incidentsWithSpillFiles.insert(id)
            let stalledWorkerID = self.activeSpillProbeWorkerID
            self.activeSpillProbeWorkerID = nil
            Self.rotateSpillIOQueueAfterTimeout(forWorkerID: stalledWorkerID)
            self.presentUnreadableSpillRecovery(error: timeoutErr, isScanFailure: true)
            GeneralFeedbackDraftStore.shared.recordRecoveredDraftLoadFailure(for: id, error: timeoutErr)
            self.cancelPendingCloseLeavingWindowOpen()
            self.updateActionAvailability()
            self.completeTerminationProbeWaitIfNeeded()
        }
        activeSpillProbeWatchdog = probeWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: probeWatchdog)

        let pendingCleanupItems = Self.pendingSiblingCleanupItems(for: id)
        let pendingCleanupByName = Dictionary(pendingCleanupItems.map { ($0.filename, $0) }, uniquingKeysWith: { first, _ in first })
        let workerID = Self.enqueueSpillWork { [weak self] _ in
            var restoredItems: [(state: PreservedMaterialState, url: URL, fileRevision: BoundedFileReader.FileRevisionSnapshot?)] = []
            var unreadableItems: [(error: Error, url: URL)] = []
            var revivedCleanupFilenames: Set<String> = []
            var directoryScanError: Error? = nil
            let scanBlock: () throws -> Void = {
                if reader == nil && enumerator == nil {
                    let txRecon = Self.reconcileInterruptedDiscardTransactionsLocked(in: dir)
                    if txRecon.unresolvedIncidentIDs.contains(id) || txRecon.hadUnparseableOrDirectoryError {
                        throw NSError(
                            domain: "com.xykong.Markdown.FeedbackMaterialDiscard",
                            code: 4,
                            userInfo: [NSLocalizedDescriptionKey: "Unresolved staged reproduction drafts remain in the recovery folder."]
                        )
                    }
                }
                let candidateURLs = try Self.listIncidentSpillURLsOnWorker(for: id, in: dir, enumerator: enumerator)
                for fileURL in candidateURLs {
                    let name = fileURL.lastPathComponent
                    // H24-12 & H27-02: Skip a pending-cleanup duplicate ONLY while its recorded
                    // survivor still verifies on disk; if the survivor disappeared or diverged,
                    // revive this copy into the restore inventory!
                    if let cleanupItem = pendingCleanupByName[name] {
                        if let survivorURL = cleanupItem.survivorURL,
                           cleanupItem.survivorExpectedStateVersion != nil || cleanupItem.survivorExpectedFileRevision != nil {
                            let survivorExpected = RetirableSpillIdentity(
                                stateVersion: cleanupItem.survivorExpectedStateVersion,
                                fileRevision: cleanupItem.survivorExpectedFileRevision
                            )
                            let status = Self.verifyRetirableSpillFile(
                                at: survivorURL,
                                expected: survivorExpected,
                                maxTotalBytes: maxTotal,
                                reader: reader
                            )
                            if status == .matches {
                                continue
                            }
                            revivedCleanupFilenames.insert(name)
                        } else {
                            continue
                        }
                    }
                    switch Self.loadSpillStateOnWorker(at: fileURL, maxTotalBytes: maxTotal, reader: reader) {
                    case .absent:
                        continue
                    case .restored(let st, let url, let fileRev):
                        restoredItems.append((st, url, fileRev))
                    case .unreadable(let err, let url):
                        unreadableItems.append((err, url))
                    }
                }
            }
            do {
                // H27-09: Hold `.spill.lock` across BOTH journal reconciliation AND enumeration
                // without swallowing lock failures so unresolved staging never looks empty!
                try Self.withInterprocessSpillLock(in: dir, enabled: (reader == nil && enumerator == nil)) {
                    try scanBlock()
                }
            } catch {
                // H22-03: Represent a directory enumeration or lock/reconciliation failure explicitly
                // as uncertain inventory instead of inventing a single unreadable primary filename.
                directoryScanError = error
            }
            DispatchQueue.main.async {
                guard let self, !self.isClosed, self.spillRestoreToken == capturedToken else { return }
                self.activeSpillProbeWatchdog?.cancel()
                self.activeSpillProbeWatchdog = nil
                self.activeSpillProbeWorkerID = nil
                self.isSpillRestoreInFlight = false
                self.hasCompletedInitialSpillProbe = true
                if !revivedCleanupFilenames.isEmpty {
                    if var existingDebt = Self.pendingSiblingCleanupDebtByIncident[id] {
                        existingDebt.removeAll { revivedCleanupFilenames.contains($0.filename) }
                        if existingDebt.isEmpty {
                            Self.pendingSiblingCleanupDebtByIncident.removeValue(forKey: id)
                        } else {
                            Self.pendingSiblingCleanupDebtByIncident[id] = existingDebt
                        }
                    }
                }
                defer { self.completeTerminationProbeWaitIfNeeded() }
                for item in restoredItems {
                    ErrorFeedback.rebaseEditRevision(for: id, atLeast: Self.maxPersistedEditRevision(in: item.state))
                }
                let currentFP = self.currentPersistedEditFingerprint()
                let userEditedTextOrResourcesDuringProbe = currentFP.resourceSelectionRevision != fingerprintAtProbeStart.resourceSelectionRevision
                let userEditedDiagToggleDuringProbe = (currentFP.diagnosticsEditRevision != fingerprintAtProbeStart.diagnosticsEditRevision)
                    || (currentFP.includeDiagnostics != fingerprintAtProbeStart.includeDiagnostics)
                let userEditedDiagContentDuringProbe = (currentFP.diagnosticsContentRevision != fingerprintAtProbeStart.diagnosticsContentRevision)
                let userEditedNotesDuringProbe = (currentFP.textEditRevision != fingerprintAtProbeStart.textEditRevision)
                let userEditedMetadataDuringProbe = !userEditedTextOrResourcesDuringProbe && (currentFP != fingerprintAtProbeStart)
                let userEditedDuringProbe = userEditedTextOrResourcesDuringProbe || userEditedMetadataDuringProbe
                let hadDeferredClose = self.pendingCloseAfterBusyOperation
                let deferredWindow = self.pendingCloseWindow

                func protect(filenames: Set<String>, error: Error?, uncertainInventory: Bool = false) {
                    guard !filenames.isEmpty || uncertainInventory else { return }
                    var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                    rec.protectedFilenames.formUnion(filenames)
                    if uncertainInventory { rec.hasUncertainDirectoryInventory = true }
                    if let error { rec.lastError = error }
                    Self.spillProtectionByIncident[id] = rec
                    Self.incidentsWithSpillFiles.insert(id)
                }

                if let directoryScanError {
                    self.hasUncertainSpillInventory = true
                    self.hasProtectedUnreadableSpill = true
                    if initialHadMemoryState || userEditedDuringProbe {
                        self.hasUnresolvedLocalSnapshotFromOpen = true
                        self.hasDirtyOriginFromProtectedDiskSpill = true
                        self.hasLocalEditsDuringUnreadableOrConflict = true
                    }
                    protect(filenames: [], error: directoryScanError, uncertainInventory: true)
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    if initialHadMemoryState || userEditedDuringProbe {
                        self.resourceSelectionRevision &+= 1
                    }
                    self.presentUnreadableSpillRecovery(error: directoryScanError, isScanFailure: true)
                    GeneralFeedbackDraftStore.shared.recordRecoveredDraftLoadFailure(for: id, error: directoryScanError)
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.updateActionAvailability()
                    return
                }

                // Directory enumeration succeeded cleanly: clear uncertain inventory flag.
                self.hasUncertainSpillInventory = false
                if var rec = Self.spillProtectionByIncident[id] {
                    rec.hasUncertainDirectoryInventory = false
                    Self.spillProtectionByIncident[id] = rec
                }

                if restoredItems.isEmpty && unreadableItems.isEmpty {
                    self.hasUnresolvedLocalSnapshotFromOpen = false
                    self.hasProtectedUnreadableSpill = false
                    self.hadPriorUnreadableSpillFailure = false
                    self.materialEditFingerprintAtConflictOrUnreadable = nil
                    self.hasLocalEditsDuringUnreadableOrConflict = false
                    self.hasSpillConflict = false
                    self.hasDirtyOriginFromProtectedDiskSpill = false
                    self.pendingPrimarySpillConflictState = nil
                    self.pendingSecondarySpillConflictState = nil
                    self.spillRecoveryIncident = nil
                    self.spillRecoveryDraft = nil
                    self.spillRecoveryMessageKey = nil
                    self.spillConflictBannerState = nil
                    self.adoptedBackingSpillOnDisk = nil
                    self.protectedDiskSnapshotsOnOpen = []
                    Self.spillProtectionByIncident.removeValue(forKey: id)
                    if Self.pendingSiblingCleanupItems(for: id).isEmpty {
                        Self.incidentsWithSpillFiles.remove(id)
                        Self.spillSummaryByIncident.removeValue(forKey: id)
                    } else {
                        self.presentPendingSiblingCleanupRecoveryIfNeeded()
                    }
                    GeneralFeedbackDraftStore.shared.markRecoveredDraftLoadCompleted(for: id, wasEmpty: true)
                    self.syncSpillRecoveryVisibility()
                    self.updateActionAvailability()
                    self.resumePendingCloseIfReady()
                    return
                }

                Self.incidentsWithSpillFiles.insert(id)

                if !unreadableItems.isEmpty {
                    let unreadableNames = Set(unreadableItems.map { $0.url.lastPathComponent })
                    protect(filenames: unreadableNames, error: unreadableItems.first?.error)
                    self.hasProtectedUnreadableSpill = true
                    var adoptedSingleReadable = false
                    if restoredItems.count == 1 && !initialHadMemoryState && !userEditedTextOrResourcesDuringProbe {
                        let single = restoredItems[0]
                        // R48 Host F-02: Hydrate readable notes/diagnostics into the live parent
                        // WITHOUT clearing the parent recovery gate while a damaged sibling exists
                        // on disk, then mark the parent explicitly awaiting damaged-sibling resolution.
                        self.adoptLoadedSpillState(
                            single.state,
                            preserveLiveDiagToggle: userEditedDiagToggleDuringProbe,
                            preserveLiveDiagContent: userEditedDiagContentDuringProbe,
                            preserveLiveNotes: userEditedNotesDuringProbe,
                            deferCompletionForDamagedSibling: true
                        )
                        adoptedSingleReadable = true
                        if let v = single.state.stateVersion {
                            Self.activeEditorAdoptedSlotVersions[id] = [single.url.lastPathComponent: v]
                        } else {
                            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: id)
                        }
                        self.adoptedBackingSpillOnDisk = (
                            filename: single.url.lastPathComponent,
                            state: single.state,
                            fileRevision: single.fileRevision
                        )
                        if hadDeferredClose {
                            protect(filenames: [single.url.lastPathComponent], error: nil)
                            self.protectedDiskSnapshotsOnOpen = [(single.url.lastPathComponent, single.state)]
                        }
                    } else if !restoredItems.isEmpty {
                        protect(filenames: Set(restoredItems.map { $0.url.lastPathComponent }), error: nil)
                        self.protectedDiskSnapshotsOnOpen = restoredItems.map { ($0.url.lastPathComponent, $0.state) }
                        self.maxScannedRevisionAtProvisionalConflict = restoredItems.map { Self.maxPersistedEditRevision(in: $0.state) }.max() ?? 0
                        self.hasSpillConflict = true
                        self.hasDirtyOriginFromProtectedDiskSpill = true
                        self.pendingPrimarySpillConflictState = restoredItems.first?.state
                        self.pendingSecondarySpillConflictState = restoredItems.last?.state
                        // R45 Host F-04: Provisionally hydrate from readable versions (when live editor
                        // is still unedited) and always settle the parent load so one damaged sibling
                        // never permanently disables parent actions or blocks selecting readable drafts.
                        if !initialHadMemoryState && !userEditedTextOrResourcesDuringProbe {
                            self.adoptLoadedSpillState(
                                restoredItems.last!.state,
                                preserveLiveDiagToggle: userEditedDiagToggleDuringProbe,
                                preserveLiveDiagContent: userEditedDiagContentDuringProbe,
                                preserveLiveNotes: userEditedNotesDuringProbe,
                                markAsProvisional: true
                            )
                        }
                    } else if initialHadMemoryState || userEditedDuringProbe {
                        self.hasDirtyOriginFromProtectedDiskSpill = true
                        self.hasLocalEditsDuringUnreadableOrConflict = true
                    }
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    if initialHadMemoryState || userEditedDuringProbe || !restoredItems.isEmpty {
                        self.resourceSelectionRevision &+= 1
                    }
                    self.presentUnreadableSpillRecovery(error: unreadableItems.first?.error, isScanFailure: false)
                    if restoredItems.isEmpty {
                        GeneralFeedbackDraftStore.shared.recordRecoveredDraftLoadFailure(for: id, error: unreadableItems.first?.error)
                    } else {
                        // R46 Host F-02 & R48 Host F-02: Both single-readable and multi-readable
                        // probes beside a damaged sibling MUST keep the parent report explicitly
                        // awaiting damaged-sibling resolution (gating Copy/Save/Continue) instead
                        // of reporting "Previous draft restored."
                        GeneralFeedbackDraftStore.shared.markRecoveredDraftRequiresVersionChoice(
                            for: id,
                            versionCount: adoptedSingleReadable ? 1 : max(2, restoredItems.count),
                            hasDamagedSibling: true
                        )
                    }
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.updateActionAvailability()
                    return
                }

                if restoredItems.count >= 2 {
                    protect(filenames: Set(restoredItems.map { $0.url.lastPathComponent }), error: nil)
                    self.protectedDiskSnapshotsOnOpen = restoredItems.map { ($0.url.lastPathComponent, $0.state) }
                    self.maxScannedRevisionAtProvisionalConflict = restoredItems.map { Self.maxPersistedEditRevision(in: $0.state) }.max() ?? 0
                    self.hasProtectedUnreadableSpill = false
                    self.hadPriorUnreadableSpillFailure = false
                    self.hasSpillConflict = true
                    self.hasDirtyOriginFromProtectedDiskSpill = true
                    self.pendingPrimarySpillConflictState = restoredItems.first?.state
                    self.pendingSecondarySpillConflictState = restoredItems.last?.state
                    if !initialHadMemoryState && !userEditedTextOrResourcesDuringProbe {
                        self.adoptLoadedSpillState(
                            restoredItems.last!.state,
                            preserveLiveDiagToggle: userEditedDiagToggleDuringProbe,
                            preserveLiveDiagContent: userEditedDiagContentDuringProbe,
                            preserveLiveNotes: userEditedNotesDuringProbe,
                            markAsProvisional: true
                        )
                    }
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    self.resourceSelectionRevision &+= 1
                    self.presentConflictSpillRecovery(
                        diskCount: restoredItems.count,
                        hasUnsavedLocalEdit: initialHadMemoryState || userEditedDuringProbe
                    )
                    // R46 Host F-05: Replace parent loading state with an explicit version-choice
                    // requirement and direct Resolve Drafts… action so closing this window never
                    // strands the report on an endless spinner.
                    GeneralFeedbackDraftStore.shared.markRecoveredDraftRequiresVersionChoice(
                        for: id,
                        versionCount: restoredItems.count,
                        hasDamagedSibling: false
                    )
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.updateActionAvailability()
                    return
                }

                // Exactly 1 readable spill file and 0 unreadable files.
                let single = restoredItems[0]
                if initialHadMemoryState && !userEditedDuringProbe {
                    let currentSnap = self.currentPreservedStateSnapshot()
                    let samePrimary = single.state.asConflictSnapshot().matchesContent(of: currentSnap.asConflictSnapshot())
                    let sameAlternates = single.state.allAlternates.count == currentSnap.allAlternates.count
                        && zip(single.state.allAlternates, currentSnap.allAlternates).allSatisfy { $0.matchesContent(of: $1) }
                    if samePrimary && sameAlternates {
                        self.hasUnresolvedLocalSnapshotFromOpen = false
                        self.hasProtectedUnreadableSpill = false
                        self.hasSpillConflict = false
                        self.hasDirtyOriginFromProtectedDiskSpill = false
                        self.spillRecoveryMessageKey = nil
                        self.spillConflictBannerState = nil
                        self.protectedDiskSnapshotsOnOpen = []
                        Self.spillProtectionByIncident.removeValue(forKey: id)
                        // H24-04: Keep durable disk backing regardless of the 24 MiB RAM cache threshold!
                        self.adoptedBackingSpillOnDisk = (
                            filename: single.url.lastPathComponent,
                            state: single.state,
                            fileRevision: single.fileRevision
                        )
                        Self.incidentsWithSpillFiles.insert(id)
                        Self.recordSpillSummary(Self.spillSummary(for: single.state), for: id, mergeWithExisting: false)
                        if let v = single.state.stateVersion {
                            Self.activeEditorAdoptedSlotVersions[id] = [single.url.lastPathComponent: v]
                        } else {
                            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: id)
                        }
                        self.presentPendingSiblingCleanupRecoveryIfNeeded()
                        self.syncSpillRecoveryVisibility()
                        self.updateActionAvailability()
                        self.resumePendingCloseIfReady()
                        return
                    }
                }
                if initialHadMemoryState || userEditedTextOrResourcesDuringProbe {
                    protect(filenames: [single.url.lastPathComponent], error: nil)
                    self.protectedDiskSnapshotsOnOpen = [(single.url.lastPathComponent, single.state)]
                    self.hasProtectedUnreadableSpill = false
                    self.hasSpillConflict = true
                    // H26-05: Mark live edits conflicting with a single protected disk file dirty
                    // so small edits (<=24 MiB) are durably preserved on close and quit!
                    self.hasDirtyOriginFromProtectedDiskSpill = true
                    self.pendingPrimarySpillConflictState = single.state
                    self.pendingSecondarySpillConflictState = nil
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    self.resourceSelectionRevision &+= 1
                    self.presentConflictSpillRecovery(diskCount: 1, hasUnsavedLocalEdit: true)
                    GeneralFeedbackDraftStore.shared.markRecoveredDraftRequiresVersionChoice(
                        for: id,
                        versionCount: 2,
                        hasDamagedSibling: false
                    )
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.updateActionAvailability()
                    return
                }

                // Clean single-file adoption (preserving any live metadata toggles made during probe, H25-09)!
                self.hasUnresolvedLocalSnapshotFromOpen = false
                self.hasDirtyOriginFromProtectedDiskSpill = false
                self.adoptLoadedSpillState(
                    single.state,
                    preserveLiveDiagToggle: userEditedDiagToggleDuringProbe,
                    preserveLiveDiagContent: userEditedDiagContentDuringProbe,
                    preserveLiveNotes: userEditedNotesDuringProbe
                )
                if let v = single.state.stateVersion {
                    Self.activeEditorAdoptedSlotVersions[id] = [single.url.lastPathComponent: v]
                } else {
                    Self.activeEditorAdoptedSlotVersions.removeValue(forKey: id)
                }
                self.adoptedBackingSpillOnDisk = (
                    filename: single.url.lastPathComponent,
                    state: single.state,
                    fileRevision: single.fileRevision
                )
                Self.recordSpillSummary(Self.spillSummary(for: single.state), for: id, mergeWithExisting: false)
                self.hasProtectedUnreadableSpill = false
                self.hadPriorUnreadableSpillFailure = false
                self.materialEditFingerprintAtConflictOrUnreadable = nil
                self.hasLocalEditsDuringUnreadableOrConflict = false
                self.hasSpillConflict = false
                self.spillRecoveryMessageKey = nil
                self.spillConflictBannerState = nil
                self.protectedDiskSnapshotsOnOpen = []
                Self.spillProtectionByIncident.removeValue(forKey: id)
                self.presentPendingSiblingCleanupRecoveryIfNeeded()
                self.syncSpillRecoveryVisibility()
                self.updateActionAvailability()

                if hadDeferredClose, let deferredWindow, !self.isChoosingDocument, !self.isValidatingResources {
                    let adoptedCurrent = self.currentPreservedStateSnapshot()
                    if self.matchesBackingState(adoptedCurrent, backing: single.state) {
                        self.pendingCloseAfterBusyOperation = false
                        self.pendingCloseWindow = nil
                        self.pendingCloseFingerprint = nil
                        self.pendingCloseOwnerValidationRevision = nil
                        self.setStatus(.none)
                        self.pendingCloseDisposition = .alreadyPreserved
                        deferredWindow.close()
                    } else {
                        self.pendingCloseFingerprint = self.currentPersistedEditFingerprint()
                        self.resumePendingCloseIfReady()
                    }
                    return
                }
                self.resumePendingCloseIfReady()
            }
        }
        activeSpillProbeWorkerID = workerID
    }

    @objc private func switchAlternateSnapshot() {
        guard !retainedAlternates.isEmpty else { return }
        cancelPendingCloseLeavingWindowOpen()
        commitCurrentEditorText()
        // H34-11: Reuse the mode-change cancellation logic BEFORE swapping slots so an in-flight
        // document read or resource validation (and its watchdog) from the previous draft cannot
        // keep Save/Open disabled or fire its timeout/error onto the replacement draft.
        cancelActiveDocumentAndResourceOperations()
        let current = RetainedConflictSnapshot(
            id: activeSnapshotID,
            sampleSlot: sampleSlot,
            documentSlot: documentSlot,
            previousDocumentSlot: previousDocumentSlot,
            activeModeIndex: activeModeIndex,
            includeDiagnostics: draft.includeDiagnostics,
            diagnosticsEditRevision: draft.diagnosticsEditRevision,
            diagnosticsContentRevision: draft.diagnosticsContentRevision,
            explicitDiagnosticsChoice: draft.explicitDiagnosticsChoice,
            userEditedDiagnostics: draft.userEditedDiagnostics,
            customDiagnostics: draft.customDiagnostics,
            notes: draft.notes,
            textEditRevision: draft.textEditRevision,
            notesCopiedFromParent: activeNotesCopiedFromParent
        )
        // Rotate through ALL retained conflict snapshots in order and restore ALL revision,
        // user-edit, and consent metadata fields atomically using `restoreNotes` so later sync
        // never compares values against stale revisions (H16-03, H17-14, H33-02).
        let next = retainedAlternates.removeFirst()
        retainedAlternates.append(current)
        activeSnapshotID = next.id
        activeNotesCopiedFromParent = next.notesCopiedFromParent
        sampleSlot = next.sampleSlot
        documentSlot = next.documentSlot
        previousDocumentSlot = next.previousDocumentSlot
        activeModeIndex = next.activeModeIndex
        draft.includeDiagnostics = next.includeDiagnostics
        draft.diagnosticsEditRevision = next.diagnosticsEditRevision
        draft.diagnosticsContentRevision = next.diagnosticsContentRevision
        draft.explicitDiagnosticsChoice = next.explicitDiagnosticsChoice
        draft.userEditedDiagnostics = next.userEditedDiagnostics
        draft.customDiagnostics = next.customDiagnostics
        draft.restoreNotes(next.notes)
        draft.textEditRevision = next.textEditRevision
        mode.selectItem(at: activeModeIndex)
        include.state = draft.includeDiagnostics ? .on : .off
        source.string = activeSlot?.text ?? ""
        resourceSelectionRevision &+= 1
        // H33-19: Clear stale ZIP prepared/progress status on draft switch and show
        // selection-changed guidance so instructions never reference the previous draft's ZIP.
        invalidatePendingZIP(clearStatusMessage: true)
        if packageURL == nil && currentStatusKind == .preparingDocument {
            setStatus(.none)
        }
        updateFiles()
        updateActionAvailability()
        syncSpillRecoveryVisibility()
    }

    @objc private func retrySpillRestore() {
        _ = startSpillRestoreRetry()
    }

    @discardableResult
    private func startSpillRestoreRetry() -> SpillRestoreRetryStartResult {
        if isSpillRestoreInFlight { return .alreadyInFlight }
        if isSpillSaveInFlight { return .deferredBehindSave }
        // H24-12: When ONLY pending sibling cleanup debt remains (no unreadable/conflict state),
        // retry removing ONLY those obsolete retired files without republishing!
        if !hasProtectedUnreadableSpill && !hasSpillConflict && !Self.pendingSiblingCleanupItems(for: draft.incident.id).isEmpty {
            Self.retryPendingSiblingCleanup(for: draft.incident.id)
            return .started
        }
        commitCurrentEditorText()
        let id = draft.incident.id
        let dir = Self.spillDirectory
        let maxTotal = Self.maxSpillTotalBytes
        let reader = Self.spillFileReaderForTesting
        let remover = Self.spillFileRemoverForTesting
        let writer = Self.spillFileWriterForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        let maxEntry = Self.maxSpillEntryBytes
        let capturedRevision = resourceSelectionRevision
        spillRestoreToken &+= 1
        let capturedToken = spillRestoreToken
        isSpillRestoreInFlight = true
        updateActionAvailability()
        activeSpillProbeWatchdog?.cancel()
        let retryWatchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.spillRestoreToken == capturedToken, self.isSpillRestoreInFlight else { return }
            self.spillRestoreToken &+= 1
            self.isSpillRestoreInFlight = false
            self.hasProtectedUnreadableSpill = true
            self.hasUncertainSpillInventory = true
            var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
            rec.hasUncertainDirectoryInventory = true
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            rec.lastError = timeoutErr
            Self.spillProtectionByIncident[id] = rec
            Self.incidentsWithSpillFiles.insert(id)
            let stalledWorkerID = self.activeSpillProbeWorkerID
            self.activeSpillProbeWorkerID = nil
            Self.rotateSpillIOQueueAfterTimeout(forWorkerID: stalledWorkerID)
            self.presentUnreadableSpillRecovery(error: timeoutErr, isScanFailure: true)
            GeneralFeedbackDraftStore.shared.recordRecoveredDraftLoadFailure(for: id, error: timeoutErr)
            self.cancelPendingCloseLeavingWindowOpen()
            self.updateActionAvailability()
            self.completeTerminationProbeWaitIfNeeded()
        }
        activeSpillProbeWatchdog = retryWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: retryWatchdog)

        let pendingCleanupItems = Self.pendingSiblingCleanupItems(for: id)
        let pendingCleanupByName = Dictionary(pendingCleanupItems.map { ($0.filename, $0) }, uniquingKeysWith: { first, _ in first })
        let workerID = Self.enqueueSpillWork { [weak self] _ in
            var restoredItems: [(state: PreservedMaterialState, url: URL, fileRevision: BoundedFileReader.FileRevisionSnapshot?)] = []
            var unreadableItems: [(error: Error, url: URL)] = []
            var revivedCleanupFilenames: Set<String> = []
            var directoryScanError: Error? = nil
            let scanBlock: () throws -> Void = {
                if reader == nil && enumerator == nil {
                    let txRecon = Self.reconcileInterruptedDiscardTransactionsLocked(in: dir)
                    if txRecon.unresolvedIncidentIDs.contains(id) || txRecon.hadUnparseableOrDirectoryError {
                        throw NSError(
                            domain: "com.xykong.Markdown.FeedbackMaterialDiscard",
                            code: 4,
                            userInfo: [NSLocalizedDescriptionKey: "Unresolved staged reproduction drafts remain in the recovery folder."]
                        )
                    }
                }
                let candidateURLs = try Self.listIncidentSpillURLsOnWorker(for: id, in: dir, enumerator: enumerator)
                for fileURL in candidateURLs {
                    let name = fileURL.lastPathComponent
                    if let cleanupItem = pendingCleanupByName[name] {
                        if let survivorURL = cleanupItem.survivorURL,
                           cleanupItem.survivorExpectedStateVersion != nil || cleanupItem.survivorExpectedFileRevision != nil {
                            let survivorExpected = RetirableSpillIdentity(
                                stateVersion: cleanupItem.survivorExpectedStateVersion,
                                fileRevision: cleanupItem.survivorExpectedFileRevision
                            )
                            let status = Self.verifyRetirableSpillFile(
                                at: survivorURL,
                                expected: survivorExpected,
                                maxTotalBytes: maxTotal,
                                reader: reader
                            )
                            if status == .matches {
                                continue
                            }
                            revivedCleanupFilenames.insert(name)
                        } else {
                            continue
                        }
                    }
                    switch Self.loadSpillStateOnWorker(at: fileURL, maxTotalBytes: maxTotal, reader: reader) {
                    case .absent:
                        continue
                    case .restored(let st, let url, let fileRev):
                        restoredItems.append((st, url, fileRev))
                    case .unreadable(let err, let url):
                        unreadableItems.append((err, url))
                    }
                }
            }
            do {
                try Self.withInterprocessSpillLock(in: dir, enabled: (reader == nil && enumerator == nil)) {
                    try scanBlock()
                }
            } catch {
                directoryScanError = error
            }
            DispatchQueue.main.async {
                guard let self, !self.isClosed, self.spillRestoreToken == capturedToken else { return }
                self.activeSpillProbeWatchdog?.cancel()
                self.activeSpillProbeWatchdog = nil
                self.activeSpillProbeWorkerID = nil
                self.isSpillRestoreInFlight = false
                if !revivedCleanupFilenames.isEmpty {
                    if var existingDebt = Self.pendingSiblingCleanupDebtByIncident[id] {
                        existingDebt.removeAll { revivedCleanupFilenames.contains($0.filename) }
                        if existingDebt.isEmpty {
                            Self.pendingSiblingCleanupDebtByIncident.removeValue(forKey: id)
                        } else {
                            Self.pendingSiblingCleanupDebtByIncident[id] = existingDebt
                        }
                    }
                }
                defer { self.completeTerminationProbeWaitIfNeeded() }
                self.updateActionAvailability()
                let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
                for item in restoredItems {
                    ErrorFeedback.rebaseEditRevision(for: id, atLeast: Self.maxPersistedEditRevision(in: item.state))
                }

                if let directoryScanError {
                    self.hasUncertainSpillInventory = true
                    self.hasProtectedUnreadableSpill = true
                    var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                    rec.hasUncertainDirectoryInventory = true
                    rec.lastError = directoryScanError
                    Self.spillProtectionByIncident[id] = rec
                    Self.incidentsWithSpillFiles.insert(id)
                    self.presentUnreadableSpillRecovery(error: directoryScanError, isScanFailure: true)
                    GeneralFeedbackDraftStore.shared.recordRecoveredDraftLoadFailure(for: id, error: directoryScanError)
                    self.cancelPendingCloseLeavingWindowOpen()
                    return
                }

                // Listing succeeded cleanly: update protections for any unreadable/existing files (H22-03).
                self.hasUncertainSpillInventory = false
                if var rec = Self.spillProtectionByIncident[id] {
                    rec.hasUncertainDirectoryInventory = false
                    Self.spillProtectionByIncident[id] = rec
                }

                if restoredItems.isEmpty && unreadableItems.isEmpty {
                    self.hasUnresolvedLocalSnapshotFromOpen = false
                    self.hasProtectedUnreadableSpill = false
                    self.hadPriorUnreadableSpillFailure = false
                    self.materialEditFingerprintAtConflictOrUnreadable = nil
                    self.hasLocalEditsDuringUnreadableOrConflict = false
                    self.hasSpillConflict = false
                    self.pendingPrimarySpillConflictState = nil
                    self.pendingSecondarySpillConflictState = nil
                    self.spillRecoveryIncident = nil
                    self.spillRecoveryDraft = nil
                    self.spillRecoveryMessageKey = nil
                    self.spillConflictBannerState = nil
                    self.adoptedBackingSpillOnDisk = nil
                    self.protectedDiskSnapshotsOnOpen = []
                    Self.spillProtectionByIncident.removeValue(forKey: id)
                    if Self.pendingSiblingCleanupItems(for: id).isEmpty {
                        Self.incidentsWithSpillFiles.remove(id)
                        Self.spillSummaryByIncident.removeValue(forKey: id)
                    } else {
                        self.presentPendingSiblingCleanupRecoveryIfNeeded()
                    }
                    GeneralFeedbackDraftStore.shared.markRecoveredDraftLoadCompleted(for: id, wasEmpty: true)
                    self.syncSpillRecoveryVisibility()
                    self.resumePendingCloseIfReady()
                    return
                }

                // R45 Host F-04: Separate unreadable-file protection from selection of valid readable
                // candidates. Only abort early when ZERO readable drafts exist; otherwise keep damaged
                // files protected on disk while offering the readable drafts for resolution!
                let unreadableNames = Set(unreadableItems.map { $0.url.lastPathComponent })
                let firstUnreadableError = unreadableItems.first?.error
                if let firstUnreadable = unreadableItems.first {
                    var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                    rec.protectedFilenames.formUnion(unreadableNames)
                    rec.lastError = firstUnreadable.error
                    Self.spillProtectionByIncident[id] = rec
                    Self.incidentsWithSpillFiles.insert(id)
                    self.hasProtectedUnreadableSpill = true
                    if restoredItems.isEmpty {
                        self.presentUnreadableSpillRecovery(error: firstUnreadable.error, isScanFailure: false)
                        GeneralFeedbackDraftStore.shared.recordRecoveredDraftLoadFailure(for: id, error: firstUnreadable.error)
                        self.cancelPendingCloseLeavingWindowOpen()
                        return
                    }
                }

                // H24-09, H35-13 & R41 F-03: Compare the actual live snapshot against the recovered
                // version, keeping the latched local-edit flag intact across repeated failed retries!
                let liveSnapBeforeChoice = self.currentPreservedStateSnapshot()
                let singleMatchesLive = (restoredItems.count == 1)
                    && self.matchesBackingState(liveSnapBeforeChoice, backing: restoredItems[0].state)
                let hasMultipleReadable = restoredItems.count >= 2
                let liveFingerprintDiffersFromConflictOpen: Bool = {
                    if let baseline = self.materialEditFingerprintAtConflictOrUnreadable {
                        let current = self.currentPersistedEditFingerprint()
                        // H26-12 & H35-13: Treat edits to material/resources, notes, or custom
                        // diagnostics text as local edits; a pure `includeDiagnostics` checkbox
                        // toggle is already preserved seamlessly by `.useRestored` (`sessionDiagnosticsToggleModified`).
                        return current.resourceSelectionRevision != baseline.resourceSelectionRevision
                            || current.diagnosticsContentRevision != baseline.diagnosticsContentRevision
                            || current.textEditRevision != baseline.textEditRevision
                    }
                    return (self.resourceSelectionRevision > self.materialEditRevisionAtUnreadableLoad
                            || capturedRevision > self.materialEditRevisionAtUnreadableLoad)
                }()
                let hasActualLocalEdits = (self.hasUnresolvedLocalSnapshotFromOpen && !singleMatchesLive)
                    || ((liveFingerprintDiffersFromConflictOpen || self.hasLocalEditsDuringUnreadableOrConflict) && !singleMatchesLive)
                let currentHasNewEdits = hasMultipleReadable
                    || self.hasSpillConflict
                    || hasActualLocalEdits
                let conflictInformativeText = ErrorFeedback.text(
                    Self.spillRestoreConflictInformativeKey(
                        diskCount: restoredItems.count,
                        hasActualLocalEdits: hasActualLocalEdits,
                        hadPriorUnreadableFailure: self.hadPriorUnreadableSpillFailure
                    )
                )
                self.lastConflictPromptInformativeTextForTesting = conflictInformativeText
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
                        alert.informativeText = conflictInformativeText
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
                    // H25-08: Mark live edits derived alongside protected disk versions dirty so
                    // close/quit persists them to a new exclusive spill file regardless of 24 MiB RAM budget!
                    if !restoredItems.isEmpty {
                        self.hasDirtyOriginFromProtectedDiskSpill = true
                    }
                    self.cancelPendingCloseLeavingWindowOpen()
                    let keepCurrentKey = "Kept your current edits. Previously saved copy remains on disk until discarded."
                    self.setStatus(.key(keepCurrentKey))
                    // R43 Host F-05: Complete the parent report's pending recovered-draft load
                    // transition using the retained live owner snapshot (honoring parent local-edit
                    // guards) while keeping all disk versions protected on disk.
                    let ownerSnap = self.currentPreservedStateSnapshot().parentOwnerSnapshot()
                    let keepCurrentDraft = IncidentDraft(self.draft.incident)
                    keepCurrentDraft.restoreNotes(ownerSnap.notes)
                    keepCurrentDraft.textEditRevision = ownerSnap.textEditRevision
                    keepCurrentDraft.includeDiagnostics = ownerSnap.includeDiagnostics
                    keepCurrentDraft.diagnosticsEditRevision = ownerSnap.diagnosticsEditRevision
                    keepCurrentDraft.explicitDiagnosticsChoice = ownerSnap.explicitDiagnosticsChoice
                    keepCurrentDraft.diagnosticsContentRevision = ownerSnap.diagnosticsContentRevision
                    keepCurrentDraft.userEditedDiagnostics = ownerSnap.userEditedDiagnostics
                    keepCurrentDraft.customDiagnostics = ownerSnap.customDiagnostics
                    GeneralFeedbackDraftStore.shared.adoptRecoveredMaterialMetadataIfUnedited(
                        from: keepCurrentDraft,
                        statusKeyOverride: keepCurrentKey,
                        deferCompletionForDamagedSibling: !unreadableNames.isEmpty
                    )
                    if !unreadableNames.isEmpty {
                        GeneralFeedbackDraftStore.shared.markRecoveredDraftRequiresVersionChoice(
                            for: id,
                            versionCount: max(1, restoredItems.count),
                            hasDamagedSibling: true
                        )
                    }
                    return
                }

                if choice == .keepBoth {
                    // H15-07, H16-03, H17-01, H17-12, H17-13, H24-01, H24-04, H24-07, H24-10, H25-09:
                    // 1. Capture the EXACT live snapshot BEFORE resolving winning display metadata (`H24-10`).
                    // 2. If the user explicitly changed diagnostics inclusion in this live session,
                    //    bump its revision above all restored disk revisions so the live choice wins (`H25-09`).
                    // 3. Compare exact saved bytes & metadata before collapsing equal IDs.
                    // 4. Always persist merged result durably on disk when reconciling disk files (`H24-04`).
                    // 5. Commit irrevocably via `SpillCommitArbiter` BEFORE retiring verified predecessors (`H24-01`, `H24-07`, `H25-03`).
                    self.commitCurrentEditorText()
                    // H-03: Rebase above ALL decoded disk versions first, then promote ANY live
                    // session diagnostics toggle (from either the parent or materials window)
                    // strictly above that disk baseline before merging so an explicit opt-out
                    // during an unreadable first probe is never overridden by an older opt-in!
                    let maxDecodedDiskRev = restoredItems.map { Self.maxPersistedEditRevision(in: $0.state) }.max() ?? 0
                    ErrorFeedback.rebaseEditRevision(for: id, atLeast: maxDecodedDiskRev)
                    if self.sessionDiagnosticsToggleModified {
                        self.draft.diagnosticsEditRevision = max(
                            self.draft.diagnosticsEditRevision,
                            ErrorFeedback.nextEditRevision(for: id)
                        )
                    }
                    let originalLiveSnap = RetainedConflictSnapshot(
                        id: self.activeSnapshotID,
                        sampleSlot: self.sampleSlot,
                        documentSlot: self.documentSlot,
                        previousDocumentSlot: self.previousDocumentSlot,
                        activeModeIndex: self.activeModeIndex,
                        includeDiagnostics: self.draft.includeDiagnostics,
                        diagnosticsEditRevision: self.draft.diagnosticsEditRevision,
                        diagnosticsContentRevision: self.draft.diagnosticsContentRevision,
                        explicitDiagnosticsChoice: self.draft.explicitDiagnosticsChoice,
                        userEditedDiagnostics: self.draft.userEditedDiagnostics,
                        customDiagnostics: self.draft.customDiagnostics,
                        notes: self.draft.notes,
                        textEditRevision: self.draft.textEditRevision,
                        notesCopiedFromParent: self.activeNotesCopiedFromParent
                    )

                    var winningIncludeDiagnostics = self.draft.includeDiagnostics
                    var winningDiagEditRev = self.draft.diagnosticsEditRevision
                    var winningExplicitChoice = self.draft.explicitDiagnosticsChoice
                    var winningUserEditedDiag = self.draft.userEditedDiagnostics
                    var winningCustomDiagnostics = self.draft.customDiagnostics
                    var winningDiagContentRev = self.draft.diagnosticsContentRevision
                    var winningNotes = self.draft.notes
                    var winningTextEditRev = self.draft.textEditRevision
                    var winningNotesCopiedFromParent = self.activeNotesCopiedFromParent

                    for item in restoredItems {
                        let st = item.state
                        if st.diagnosticsEditRevision > winningDiagEditRev {
                            winningIncludeDiagnostics = st.includeDiagnostics
                            winningDiagEditRev = st.diagnosticsEditRevision
                            winningExplicitChoice = st.explicitDiagnosticsChoice
                        }
                        if st.diagnosticsContentRevision > winningDiagContentRev {
                            winningCustomDiagnostics = st.customDiagnostics
                            winningDiagContentRev = st.diagnosticsContentRevision
                            winningUserEditedDiag = st.userEditedDiagnostics
                        } else if st.userEditedDiagnostics && st.diagnosticsContentRevision == winningDiagContentRev {
                            winningUserEditedDiag = true
                        }
                        if st.textEditRevision > winningTextEditRev {
                            winningNotes = st.notes
                            winningTextEditRev = st.textEditRevision
                            winningNotesCopiedFromParent = Self.utf8Equal(st.notes, originalLiveSnap.notes)
                                ? self.activeNotesCopiedFromParent
                                : false
                        }
                    }

                    let currentSnap = RetainedConflictSnapshot(
                        id: self.activeSnapshotID,
                        sampleSlot: self.sampleSlot,
                        documentSlot: self.documentSlot,
                        previousDocumentSlot: self.previousDocumentSlot,
                        activeModeIndex: self.activeModeIndex,
                        includeDiagnostics: winningIncludeDiagnostics,
                        diagnosticsEditRevision: winningDiagEditRev,
                        diagnosticsContentRevision: winningDiagContentRev,
                        explicitDiagnosticsChoice: winningExplicitChoice,
                        userEditedDiagnostics: winningUserEditedDiag,
                        customDiagnostics: winningCustomDiagnostics,
                        notes: winningNotes,
                        textEditRevision: winningTextEditRev,
                        notesCopiedFromParent: winningNotesCopiedFromParent
                    )
                    var mergedAlternates: [RetainedConflictSnapshot] = []
                    var requiredDistinctSnapshots: [RetainedConflictSnapshot] = [currentSnap]
                    func appendUnique(_ incoming: RetainedConflictSnapshot) {
                        if incoming.matchesRecoveryIdentity(of: currentSnap) { return }
                        if mergedAlternates.contains(where: { $0.matchesRecoveryIdentity(of: incoming) }) { return }
                        var candidate = incoming
                        if candidate.id == currentSnap.id || mergedAlternates.contains(where: { $0.id == candidate.id }) {
                            candidate.id = UUID()
                        }
                        mergedAlternates.append(candidate)
                        requiredDistinctSnapshots.append(candidate)
                    }
                    for existing in self.retainedAlternates {
                        appendUnique(existing)
                    }
                    for item in restoredItems {
                        var primarySnap = item.state.asConflictSnapshot()
                        // R40 F-01 & R47 Host F-04: A distinct disk version kept via Keep Both retains
                        // independent note provenance (`notesCopiedFromParent = false`), while preserving
                        // auto-copied flags on any nested displaced-document alternates.
                        if !primarySnap.matchesRecoveryIdentity(of: currentSnap) {
                            primarySnap.notesCopiedFromParent = false
                        }
                        appendUnique(primarySnap)
                        for snap in item.state.allAlternates {
                            appendUnique(snap)
                        }
                    }
                    // H24-10: Preserve the exact original live snapshot whenever its notes or
                    // custom diagnostics were overwritten by winning display metadata (or when
                    // resolving metadata would otherwise collapse distinct snapshots to one),
                    // while keeping explicit privacy-opt-out upgrades on distinct bodies clean (`H17-14`)!
                    let liveNotesOrDiagContentOverwritten =
                        !originalLiveSnap.notes.utf8.elementsEqual(winningNotes.utf8)
                        || (originalLiveSnap.customDiagnostics == nil) != (winningCustomDiagnostics == nil)
                        || ((originalLiveSnap.customDiagnostics != nil)
                            && !(originalLiveSnap.customDiagnostics!.utf8.elementsEqual(winningCustomDiagnostics!.utf8)))
                    if liveNotesOrDiagContentOverwritten || mergedAlternates.isEmpty {
                        appendUnique(originalLiveSnap)
                    }

                    let proposedCombined = PreservedMaterialState(
                        stateVersion: UUID(),
                        activeSnapshotID: self.activeSnapshotID,
                        liveParentOwnerSnapshotID: self.liveParentOwnerSnapshotID ?? self.activeSnapshotID,
                        sampleSlot: self.sampleSlot,
                        documentSlot: self.documentSlot,
                        previousDocumentSlot: self.previousDocumentSlot,
                        activeModeIndex: self.activeModeIndex,
                        includeDiagnostics: winningIncludeDiagnostics,
                        diagnosticsEditRevision: winningDiagEditRev,
                        diagnosticsContentRevision: winningDiagContentRev,
                        explicitDiagnosticsChoice: winningExplicitChoice,
                        userEditedDiagnostics: winningUserEditedDiag,
                        customDiagnostics: winningCustomDiagnostics,
                        notes: winningNotes,
                        textEditRevision: winningTextEditRev,
                        notesCopiedFromParent: winningNotesCopiedFromParent,
                        alternateSnapshot: mergedAlternates.first,
                        additionalAlternates: Array(mergedAlternates.dropFirst())
                    )
                    let combinedSnapshots = proposedCombined.allDistinctSnapshots()
                    let allDistinctPreserved = requiredDistinctSnapshots.allSatisfy { req in
                        combinedSnapshots.contains { $0.matchesRecoveryIdentity(of: req) }
                    }
                    guard allDistinctPreserved else {
                        self.cancelPendingCloseLeavingWindowOpen()
                        self.setStatus(.key("Could not save all draft versions together within the local storage limit. Existing files were kept on disk; save or discard a version manually.", tone: .warning))
                        return
                    }
                    let preMergeDiagEditRev = self.draft.diagnosticsEditRevision
                    let preMergeDiagContentRev = self.draft.diagnosticsContentRevision
                    let preMergeTextEditRev = self.draft.textEditRevision
                    let preMergeFingerprint = self.currentPersistedEditFingerprint()
                    let diskURLsToRetire = restoredItems.map(\.url)

                    let applyAdoptedKeepBothState: (Bool) -> Bool = { [weak self] consumedDiskFiles in
                        guard let self else { return false }
                        let diagToggleChanged = (self.draft.diagnosticsEditRevision != preMergeDiagEditRev)
                        let diagContentChanged = (self.draft.diagnosticsContentRevision != preMergeDiagContentRev)
                        let notesChanged = (self.draft.textEditRevision != preMergeTextEditRev)
                        let localEditsChanged = (self.currentPersistedEditFingerprint() != preMergeFingerprint)
                        guard consumedDiskFiles else {
                            self.updateFiles()
                            self.updateActionAvailability()
                            self.syncSpillRecoveryVisibility()
                            return false
                        }
                        self.hasUserEditedLocalMaterials = true
                        self.hasUnresolvedLocalSnapshotFromOpen = false
                        if !diagToggleChanged {
                            self.draft.includeDiagnostics = winningIncludeDiagnostics
                            self.draft.diagnosticsEditRevision = winningDiagEditRev
                            self.draft.explicitDiagnosticsChoice = winningExplicitChoice
                        }
                        if !diagContentChanged {
                            self.draft.customDiagnostics = winningCustomDiagnostics
                            self.draft.diagnosticsContentRevision = winningDiagContentRev
                            self.draft.userEditedDiagnostics = winningUserEditedDiag
                        }
                        if !notesChanged {
                            self.draft.restoreNotes(winningNotes)
                            self.draft.textEditRevision = winningTextEditRev
                            self.activeNotesCopiedFromParent = winningNotesCopiedFromParent
                        }
                        self.commitCurrentEditorText()
                        let liveActiveSnap = RetainedConflictSnapshot(
                            id: self.activeSnapshotID,
                            sampleSlot: self.sampleSlot,
                            documentSlot: self.documentSlot,
                            previousDocumentSlot: self.previousDocumentSlot,
                            activeModeIndex: self.activeModeIndex,
                            includeDiagnostics: self.draft.includeDiagnostics,
                            diagnosticsEditRevision: self.draft.diagnosticsEditRevision,
                            diagnosticsContentRevision: self.draft.diagnosticsContentRevision,
                            explicitDiagnosticsChoice: self.draft.explicitDiagnosticsChoice,
                            userEditedDiagnostics: self.draft.userEditedDiagnostics,
                            customDiagnostics: self.draft.customDiagnostics,
                            notes: self.draft.notes,
                            textEditRevision: self.draft.textEditRevision
                        )
                        let liveAlternatesBeforeAdopt = self.retainedAlternates
                        var reconciledAlternates: [RetainedConflictSnapshot] = []
                        func appendReconciled(_ incoming: RetainedConflictSnapshot) {
                            if incoming.matchesRecoveryIdentity(of: liveActiveSnap) { return }
                            if reconciledAlternates.contains(where: { $0.matchesRecoveryIdentity(of: incoming) }) { return }
                            var candidate = incoming
                            if candidate.id == self.activeSnapshotID || reconciledAlternates.contains(where: { $0.id == candidate.id }) {
                                candidate.id = UUID()
                            }
                            reconciledAlternates.append(candidate)
                        }
                        for liveAlt in liveAlternatesBeforeAdopt {
                            appendReconciled(liveAlt)
                        }
                        for mergedAlt in mergedAlternates {
                            appendReconciled(mergedAlt)
                        }
                        self.retainedAlternates = reconciledAlternates
                        self.include.state = self.draft.includeDiagnostics ? .on : .off
                        self.hasProtectedUnreadableSpill = !unreadableNames.isEmpty
                        if unreadableNames.isEmpty {
                            self.hadPriorUnreadableSpillFailure = false
                        }
                        self.materialEditFingerprintAtConflictOrUnreadable = nil
                        self.hasLocalEditsDuringUnreadableOrConflict = false
                        self.hasSpillConflict = false
                        self.pendingPrimarySpillConflictState = nil
                        self.pendingSecondarySpillConflictState = nil
                        self.spillRecoveryIncident = nil
                        self.spillRecoveryDraft = nil
                        self.spillRecoveryMessageKey = nil
                        self.spillConflictBannerState = nil
                        self.protectedDiskSnapshotsOnOpen = []
                        if unreadableNames.isEmpty {
                            Self.spillProtectionByIncident.removeValue(forKey: id)
                        } else {
                            var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                            rec.protectedFilenames = unreadableNames
                            rec.lastError = firstUnreadableError ?? rec.lastError
                            Self.spillProtectionByIncident[id] = rec
                            Self.incidentsWithSpillFiles.insert(id)
                            self.presentUnreadableSpillRecovery(error: firstUnreadableError, isScanFailure: false)
                        }
                        self.resourceSelectionRevision &+= 1
                        self.invalidatePendingZIP(clearStatusMessage: false)
                        self.updateFiles()
                        self.updateActionAvailability()
                        self.syncSpillRecoveryVisibility()
                        // H-05 & R45 Host F-01: Build the parent general-report update from the
                        // reconciled `parentOwnerSnapshot()` (NOT `self.draft`!) so when a retained
                        // alternate owns the parent report, Keep Both never overwrites that alternate's
                        // notes with the displayed slot's higher-revision notes on quit!
                        let ownerSnap = self.currentPreservedStateSnapshot().parentOwnerSnapshot()
                        let parentSyncDraft = IncidentDraft(self.draft.incident)
                        parentSyncDraft.restoreNotes(ownerSnap.notes)
                        parentSyncDraft.textEditRevision = ownerSnap.textEditRevision
                        parentSyncDraft.includeDiagnostics = ownerSnap.includeDiagnostics
                        parentSyncDraft.diagnosticsEditRevision = ownerSnap.diagnosticsEditRevision
                        parentSyncDraft.explicitDiagnosticsChoice = ownerSnap.explicitDiagnosticsChoice
                        parentSyncDraft.diagnosticsContentRevision = ownerSnap.diagnosticsContentRevision
                        parentSyncDraft.userEditedDiagnostics = ownerSnap.userEditedDiagnostics
                        parentSyncDraft.customDiagnostics = ownerSnap.customDiagnostics
                        GeneralFeedbackDraftStore.shared.adoptRecoveredMaterialMetadataIfUnedited(
                            from: parentSyncDraft,
                            deferCompletionForDamagedSibling: !unreadableNames.isEmpty
                        )
                        if !unreadableNames.isEmpty {
                            GeneralFeedbackDraftStore.shared.markRecoveredDraftRequiresVersionChoice(
                                for: id,
                                versionCount: 1,
                                hasDamagedSibling: true
                            )
                        }
                        return localEditsChanged
                    }

                    let finishKeepBothPresentation: (Bool, Bool) -> Void = { [weak self] consumedDiskFiles, hadMidWriteLocalEdits in
                        guard let self, !self.isClosed else { return }
                        if consumedDiskFiles {
                            self.setStatus(.key("Kept all saved versions. Use Switch Saved Draft to switch between retained drafts.", tone: .success))
                            if !self.switchAlternateSnapshotButton.isHidden {
                                let announcement = ErrorFeedback.text("Kept all saved versions. Use Switch Saved Draft to switch between retained drafts.")
                                let userInfo: [NSAccessibility.NotificationUserInfoKey: Any] = [
                                    .announcement: announcement,
                                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                                ]
                                let target: Any = self.window ?? self.switchAlternateSnapshotButton
                                Self.accessibilityNotificationObserverForTesting?(target, .announcementRequested, userInfo)
                                NSAccessibility.post(element: target, notification: .announcementRequested, userInfo: userInfo)
                            }
                            if hadMidWriteLocalEdits {
                                self.cancelPendingCloseLeavingWindowOpen()
                            } else {
                                self.resumePendingCloseIfReady()
                            }
                        } else {
                            self.cancelPendingCloseLeavingWindowOpen()
                            self.setStatus(.key("Could not save all draft versions together within the local storage limit. Existing files were kept on disk; save or discard a version manually.", tone: .warning))
                        }
                    }

                    // H24-04: Always persist durably to disk whenever merging previously on-disk
                    // versions (regardless of the 24 MiB RAM cache threshold!) so process restart
                    // never loses merged drafts after deleting the original input files!
                    self.isSpillSaveInFlight = true
                    self.spillSaveOperationToken &+= 1
                    let capturedSaveOpToken = self.spillSaveOperationToken
                    let arbiter = Self.beginSpillCommitArbiter(for: id)
                    self.activeSpillCommitArbiter = arbiter
                    self.activeSpillSavePendingState = proposedCombined
                    let saveToken = Self.beginTrackedSpillSave(for: id)
                    self.activeTrackedSpillSaveToken = saveToken
                    self.updateActionAvailability()

                    self.activeSpillSaveWatchdog?.cancel()
                    let mergeWatchdog = DispatchWorkItem { [weak self] in
                        guard let self, !self.isClosed, self.spillSaveOperationToken == capturedSaveOpToken, self.isSpillSaveInFlight else { return }
                        // H24-01 & H26-20: Use the worker-captured file revision from the arbiter
                        // without any synchronous `lstat` on the main thread!
                        let committedInfo = Self.cancelOrMarkTimedOutSpillCommitArbiter(arbiter)
                        if self.activeSpillCommitArbiter === arbiter { self.activeSpillCommitArbiter = nil }
                        let stalledWorkerID = self.activeSpillSaveWorkerID
                        self.activeSpillSaveWorkerID = nil
                        self.activeSpillSavePendingState = nil
                        self.spillSaveOperationToken &+= 1
                        let postWatchdogOpToken = self.spillSaveOperationToken
                        self.isSpillSaveInFlight = false
                        if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                        Self.rotateSpillIOQueueAfterTimeout(forWorkerID: stalledWorkerID)
                        if let committedInfo {
                            Self.incidentsWithSpillFiles.insert(id)
                            Self.recordSpillSummary(Self.spillSummary(for: proposedCombined), for: id, mergeWithExisting: false)
                            let hadMidWriteEdits = applyAdoptedKeepBothState(true)
                            self.adoptedBackingSpillOnDisk = (
                                filename: committedInfo.url.lastPathComponent,
                                state: proposedCombined,
                                fileRevision: committedInfo.fileRevision
                            )
                            self.hasDirtyOriginFromProtectedDiskSpill = false
                            self.pendingMissingBackingFilename = nil
                            if committedInfo.fileRevision == nil {
                                self.scheduleBackgroundBackingRevisionRefresh(
                                    for: committedInfo.url,
                                    expectedOpToken: postWatchdogOpToken
                                )
                            }
                            if !hadMidWriteEdits, let ver = proposedCombined.stateVersion {
                                Self.activeEditorAdoptedSlotVersions[id] = [committedInfo.url.lastPathComponent: ver]
                            } else {
                                Self.activeEditorAdoptedSlotVersions.removeValue(forKey: id)
                            }
                            Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: !hadMidWriteEdits)
                            finishKeepBothPresentation(true, hadMidWriteEdits)
                        } else {
                            self.hadSpillSaveFailureBeforeManualRescue = true
                            _ = applyAdoptedKeepBothState(false)
                            Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: false)
                            finishKeepBothPresentation(false, false)
                        }
                    }
                    self.activeSpillSaveWatchdog = mergeWatchdog
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: mergeWatchdog)

                    let existingProtectedNames = Set(diskURLsToRetire.map { $0.lastPathComponent })
                    var expectedRetirableIdentities: [String: RetirableSpillIdentity] = [:]
                    for item in restoredItems {
                        expectedRetirableIdentities[item.url.lastPathComponent] = RetirableSpillIdentity(
                            stateVersion: item.state.stateVersion,
                            fileRevision: item.fileRevision
                        )
                    }
                    let redundancy = Self.captureQuotaRedundancySnapshot(
                        writingIncidentID: id,
                        protectedIncidentFilenames: existingProtectedNames
                    )
                    let unretiredRedundancy = QuotaRedundancySnapshot(
                        protectedFilenames: redundancy.protectedFilenames.subtracting(existingProtectedNames),
                        backedVersionByFilename: redundancy.backedVersionByFilename,
                        backedVersionByIncidentPrefix: redundancy.backedVersionByIncidentPrefix
                    )
                    let activeCleanupDebtNames = Self.pendingSiblingCleanupFilenames(for: id)
                    let mergeWorkerID = Self.enqueueSpillWork { [weak self] _ in
                        defer { Self.finishSpillCommitArbiter(arbiter) }
                        // First try writing a fresh exclusive file while keeping all retiring files
                        // protected and counted in peak quota on disk; retire `existingProtectedNames`
                        // ONLY AFTER irrevocable commit & identity verification (`H25-03`)!
                        var writeOutcome = Self.writeSpillStateOnWorker(
                            proposedCombined,
                            for: id,
                            protectedIncidentFilenames: existingProtectedNames,
                            allowedRetirableFilenames: [],
                            postCommitRetirableFilenames: existingProtectedNames,
                            expectedRetirableIdentities: expectedRetirableIdentities,
                            pendingCleanupDebtNames: activeCleanupDebtNames,
                            commitArbiter: arbiter,
                            useExclusiveVersionedFilename: true,
                            dir: dir,
                            maxEntryBytes: maxEntry,
                            maxTotalBytes: maxTotal,
                            redundancy: redundancy,
                            reader: reader,
                            writer: writer,
                            remover: remover,
                            enumerator: enumerator
                        )
                        // Note: If the fresh-file write exceeded tight quota only because existing files
                        // are still on disk before retirement, try in-place replacement of the largest
                        // retiring slot under `SpillCommitArbiter` coordination (`H19-11`, `H24-07`, `H25-03`)!
                        if case .quotaExceeded = writeOutcome, Self.isSpillCommitArbiterActive(arbiter) {
                            let fittingTargetName: String? = {
                                guard proposedCombined.approximateByteSize <= maxEntry,
                                      let data = try? JSONEncoder().encode(proposedCombined),
                                      data.count <= maxTotal else {
                                    return nil
                                }
                                let allEntries: [(url: URL, mtime: Date, size: Int)]
                                if let enumerator {
                                    guard let listed = try? enumerator(dir) else { return nil }
                                    allEntries = listed
                                } else {
                                    guard let files = try? FileManager.default.contentsOfDirectory(
                                        at: dir,
                                        includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
                                    ) else { return nil }
                                    var collected: [(url: URL, mtime: Date, size: Int)] = []
                                    for file in files {
                                        let name = file.lastPathComponent
                                        if file.pathExtension == "json" && !name.hasPrefix(Self.discardTransactionPrefix) {
                                            guard let vals = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                                                  vals.isRegularFile == true,
                                                  vals.isSymbolicLink != true,
                                                  let sz = vals.fileSize, sz >= 0 else { continue }
                                            collected.append((file, vals.contentModificationDate ?? .distantPast, sz))
                                        } else if (name.hasPrefix(Self.discardStagePrefix) && file.pathExtension == "tmp")
                                            || (name.hasPrefix(Self.discardRollbackPrefix) && file.pathExtension == "bak") {
                                            guard let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                                                  vals.isRegularFile == true,
                                                  vals.isSymbolicLink != true,
                                                  let sz = vals.fileSize, sz >= 0 else { continue }
                                            collected.append((file, .distantPast, sz))
                                        }
                                    }
                                    allEntries = collected
                                }
                                let sizeByName = Dictionary(allEntries.map { ($0.url.lastPathComponent, $0.size) }, uniquingKeysWith: { first, _ in first })
                                let totalExistingBytes = allEntries.reduce(0) { $0 + $1.size }
                                let primaryName = Self.primarySpillFilename(for: id)
                                let orderedCandidates = existingProtectedNames.sorted { lhs, rhs in
                                    let ls = sizeByName[lhs] ?? 0
                                    let rs = sizeByName[rhs] ?? 0
                                    if ls != rs { return ls > rs }
                                    if lhs == primaryName { return true }
                                    if rhs == primaryName { return false }
                                    return lhs < rhs
                                }
                                if existingProtectedNames.contains(primaryName),
                                   (totalExistingBytes - (sizeByName[primaryName] ?? 0)) + data.count <= maxTotal {
                                    return primaryName
                                }
                                for candidate in orderedCandidates {
                                    let candidateSize = sizeByName[candidate] ?? 0
                                    if (totalExistingBytes - candidateSize) + data.count <= maxTotal {
                                        return candidate
                                    }
                                }
                                return nil
                            }()
                            if let fittingTargetName, Self.isSpillCommitArbiterActive(arbiter) {
                                writeOutcome = Self.writeSpillStateOnWorker(
                                    proposedCombined,
                                    for: id,
                                    protectedIncidentFilenames: existingProtectedNames.subtracting([fittingTargetName]),
                                    allowedRetirableFilenames: [],
                                    postCommitRetirableFilenames: existingProtectedNames.subtracting([fittingTargetName]),
                                    expectedRetirableIdentities: expectedRetirableIdentities,
                                    pendingCleanupDebtNames: activeCleanupDebtNames,
                                    preferredTargetName: fittingTargetName,
                                    commitArbiter: arbiter,
                                    useExclusiveVersionedFilename: false,
                                    dir: dir,
                                    maxEntryBytes: maxEntry,
                                    maxTotalBytes: maxTotal,
                                    redundancy: unretiredRedundancy,
                                    reader: reader,
                                    writer: writer,
                                    remover: remover,
                                    enumerator: enumerator
                                )
                            }
                        }
                        var writtenURL: URL? = nil
                        var writtenFileRev: BoundedFileReader.FileRevisionSnapshot? = nil
                        var failedRetirements: [PendingSiblingCleanupItem] = []
                        var unexpectedSiblings: [String] = []
                        if case .succeeded(let targetURL, let fileRev, _, let failed, let unexpected) = writeOutcome {
                            writtenURL = targetURL
                            writtenFileRev = fileRev
                            failedRetirements = failed
                            unexpectedSiblings = unexpected
                        }
                        let committedIrrevocably = Self.isSpillCommitArbiterCommitted(arbiter)
                        Self.beforeKeepBothMainDeliveryHookForTesting?()
                        DispatchQueue.main.async {
                            guard let self else {
                                // H24-01: NEVER delete an irrevocably committed replacement!
                                // H24-14: `finishTrackedSpillSave` is a no-op if token already settled!
                                if let writtenURL, committedIrrevocably {
                                    Self.incidentsWithSpillFiles.insert(id)
                                    Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                                }
                                Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: writtenURL != nil && committedIrrevocably)
                                return
                            }
                            guard self.spillSaveOperationToken == capturedSaveOpToken else {
                                // H24-01: Watchdog fired while predecessor removal was paused!
                                // NEVER delete `writtenURL` once `committedIrrevocably == true`!
                                if let writtenURL, committedIrrevocably {
                                    Self.incidentsWithSpillFiles.insert(id)
                                    if self.adoptedBackingSpillOnDisk == nil {
                                        self.adoptedBackingSpillOnDisk = (
                                            filename: writtenURL.lastPathComponent,
                                            state: proposedCombined,
                                            fileRevision: writtenFileRev
                                        )
                                        self.hasDirtyOriginFromProtectedDiskSpill = false
                                    } else if self.adoptedBackingSpillOnDisk?.filename != writtenURL.lastPathComponent {
                                        var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                                        rec.protectedFilenames.insert(writtenURL.lastPathComponent)
                                        Self.spillProtectionByIncident[id] = rec
                                    }
                                    if !unexpectedSiblings.isEmpty {
                                        var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                                        rec.protectedFilenames.formUnion(unexpectedSiblings)
                                        Self.spillProtectionByIncident[id] = rec
                                        self.hasSpillConflict = true
                                        self.presentConflictSpillRecovery(diskCount: unexpectedSiblings.count + 1, hasUnsavedLocalEdit: false)
                                    }
                                    Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                                }
                                return
                            }
                            self.activeSpillSaveWatchdog?.cancel()
                            self.activeSpillSaveWatchdog = nil
                            if self.activeSpillCommitArbiter === arbiter { self.activeSpillCommitArbiter = nil }
                            self.activeSpillSaveWorkerID = nil
                            self.activeSpillSavePendingState = nil
                            if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                            self.isSpillSaveInFlight = false
                            if let writtenURL {
                                Self.preservedStates.removeValue(forKey: id)
                                Self.spillingEvictedStates.removeValue(forKey: id)
                                Self.preservedOrder.removeAll { $0 == id }
                                Self.incidentsWithSpillFiles.insert(id)
                                Self.recordSpillSummary(
                                    Self.spillSummary(for: proposedCombined),
                                    for: id,
                                    mergeWithExisting: !unexpectedSiblings.isEmpty
                                )
                                let hadMidWriteEdits = applyAdoptedKeepBothState(true)
                                self.adoptedBackingSpillOnDisk = (
                                    filename: writtenURL.lastPathComponent,
                                    state: proposedCombined,
                                    fileRevision: writtenFileRev
                                )
                                self.hasDirtyOriginFromProtectedDiskSpill = false
                                if !self.isClosed, !hadMidWriteEdits, let ver = proposedCombined.stateVersion {
                                    Self.activeEditorAdoptedSlotVersions[id] = [writtenURL.lastPathComponent: ver]
                                } else {
                                    Self.activeEditorAdoptedSlotVersions.removeValue(forKey: id)
                                }
                                if !unexpectedSiblings.isEmpty {
                                    var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                                    rec.protectedFilenames.formUnion(unexpectedSiblings)
                                    Self.spillProtectionByIncident[id] = rec
                                    self.hasSpillConflict = true
                                    self.presentConflictSpillRecovery(diskCount: unexpectedSiblings.count + 1, hasUnsavedLocalEdit: false)
                                }
                                Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                                Self.finishTrackedSpillSave(
                                    saveToken,
                                    incidentID: id,
                                    durableForLatestRevision: !hadMidWriteEdits
                                )
                                finishKeepBothPresentation(true, hadMidWriteEdits)
                                if !failedRetirements.isEmpty {
                                    self.setStatus(.key("Your latest draft was saved, but an older temporary copy could not be removed from disk. Retry cleanup when ready.", tone: .warning))
                                }
                            } else {
                                _ = applyAdoptedKeepBothState(false)
                                Self.finishTrackedSpillSave(
                                    saveToken,
                                    incidentID: id,
                                    durableForLatestRevision: false
                                )
                                finishKeepBothPresentation(false, false)
                            }
                        }
                    }
                    self.activeSpillSaveWorkerID = mergeWorkerID
                    Self.attachWorkerID(mergeWorkerID, to: arbiter)
                    return
                }

                // `.useRestored` (H18-05, H24-04, H26-04, H26-12): Always preserve durable disk
                // backing for the chosen version regardless of the 24 MiB RAM cache threshold,
                // preserve explicit session diagnostics opt-out on single-copy retry, and verify
                // BOTH survivor and every redundant duplicate under `.spill.lock` before removing!
                struct RestoredDuplicateCandidate {
                    let url: URL
                    let stateVersion: UUID?
                    let fileRevision: BoundedFileReader.FileRevisionSnapshot?
                    let approximateByteSize: Int
                }
                var distinctRestored: [(url: URL, state: PreservedMaterialState, fileRevision: BoundedFileReader.FileRevisionSnapshot?)] = []
                var duplicateCandidatesByDistinctIndex: [[RestoredDuplicateCandidate]] = []
                for item in restoredItems {
                    let candidate = RestoredDuplicateCandidate(
                        url: item.url,
                        stateVersion: item.state.stateVersion,
                        fileRevision: item.fileRevision,
                        approximateByteSize: item.state.approximateByteSize
                    )
                    // R45 Host F-05 & R47 Host F-04: Use full behavioral, revision, provenance, and
                    // normalized parent-owner equivalence so files with identical visible bytes but
                    // distinct revisions, explicit diagnostics choices, or note provenance remain
                    // distinct choices and are never deleted as duplicates!
                    if let existingIdx = distinctRestored.firstIndex(where: { existing in
                        existing.state.matchesRecoveryIdentityAndParentOwner(of: item.state)
                    }) {
                        duplicateCandidatesByDistinctIndex[existingIdx].append(candidate)
                    } else {
                        distinctRestored.append((url: item.url, state: item.state, fileRevision: item.fileRevision))
                        duplicateCandidatesByDistinctIndex.append([candidate])
                    }
                }

                let chosenIndex: Int
                if distinctRestored.count >= 2 {
                    // R46 Host F-11: Use a single-line excerpt of owner notes before falling back
                    // to the internal spill filename so text-only drafts of equal byte size remain
                    // distinguishable directly in the version picker.
                    let baseSnippets: [(snippet: String, usedOwnerNotes: Bool)] = distinctRestored.map { item in
                        let samplePreview = item.state.sampleSlot.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        let docPreview = item.state.documentSlot?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let ownerNotesPreview = item.state.parentOwnerSnapshot().notes.trimmingCharacters(in: .whitespacesAndNewlines)
                        let rawSnippet: String
                        let usedOwnerNotes: Bool
                        if !samplePreview.isEmpty {
                            rawSnippet = samplePreview
                            usedOwnerNotes = false
                        } else if !docPreview.isEmpty {
                            rawSnippet = docPreview
                            usedOwnerNotes = false
                        } else if !ownerNotesPreview.isEmpty {
                            rawSnippet = ownerNotesPreview
                            usedOwnerNotes = true
                        } else {
                            rawSnippet = ""
                            usedOwnerNotes = false
                        }
                        let singleLine = rawSnippet.isEmpty
                            ? item.url.lastPathComponent
                            : String(rawSnippet.prefix(48))
                                .replacingOccurrences(of: "\r\n", with: " ")
                                .replacingOccurrences(of: "\n", with: " ")
                                .replacingOccurrences(of: "\r", with: " ")
                        return (singleLine, usedOwnerNotes)
                    }
                    let hasDuplicateSnippets = Set(baseSnippets.map(\.snippet)).count < baseSnippets.count
                    let choices: [SpillRestoreVersionChoice] = distinctRestored.enumerated().map { idx, item in
                        let snippetInfo = baseSnippets[idx]
                        let sizeLabel = Self.formattedByteCount(item.state.approximateByteSize)
                        var previewText = "#\(idx + 1) · \(sizeLabel) · \(snippetInfo.snippet)"
                        // R45 Host F-05: Disambiguate choices that share identical content previews
                        // by showing which version supplies the report notes (or filename/slot index
                        // if the owner-notes prefix itself collided).
                        if hasDuplicateSnippets {
                            let ownerNotes = item.state.parentOwnerSnapshot().notes
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .replacingOccurrences(of: "\r\n", with: " ")
                                .replacingOccurrences(of: "\n", with: " ")
                                .replacingOccurrences(of: "\r", with: " ")
                            if !snippetInfo.usedOwnerNotes && !ownerNotes.isEmpty {
                                previewText += " · \(String(ownerNotes.prefix(32)))"
                            } else if let ownerAltIdx = item.state.normalizedParentOwnerAlternateIndex() {
                                previewText += " · #\(ownerAltIdx + 2)"
                            } else if snippetInfo.usedOwnerNotes {
                                previewText += " · \(item.url.lastPathComponent)"
                            }
                        }
                        return SpillRestoreVersionChoice(
                            filename: item.url.lastPathComponent,
                            preview: previewText,
                            sampleText: item.state.sampleSlot.text,
                            documentText: item.state.documentSlot?.text,
                            approximateByteSize: item.state.approximateByteSize
                        )
                    }
                    if let picker = Self.chooseSpillRestoreVersionForTesting {
                        guard let picked = picker(self, choices), distinctRestored.indices.contains(picked) else {
                            GeneralFeedbackDraftStore.shared.markRecoveredDraftRequiresVersionChoice(
                                for: id,
                                versionCount: distinctRestored.count,
                                hasDamagedSibling: !unreadableNames.isEmpty
                            )
                            self.cancelPendingCloseLeavingWindowOpen()
                            return
                        }
                        chosenIndex = picked
                    } else if FeedbackPanelStyle.isRunningUnderXCTest {
                        chosenIndex = 0
                    } else {
                        let alert = NSAlert()
                        alert.alertStyle = .informational
                        alert.messageText = ErrorFeedback.text("Choose Saved Version to Restore")
                        alert.informativeText = ErrorFeedback.text("Multiple saved versions exist on disk. Choose which version to restore; unchosen versions will stay protected on disk until restored or discarded.")
                        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
                        for c in choices {
                            popup.menu?.addItem(NSMenuItem(title: c.preview, action: nil, keyEquivalent: ""))
                        }
                        popup.selectItem(at: 0)
                        alert.accessoryView = popup
                        alert.addButton(withTitle: ErrorFeedback.text("Use Restored Copy"))
                        alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
                        guard alert.runModal() == .alertFirstButtonReturn else {
                            GeneralFeedbackDraftStore.shared.markRecoveredDraftRequiresVersionChoice(
                                for: id,
                                versionCount: distinctRestored.count,
                                hasDamagedSibling: !unreadableNames.isEmpty
                            )
                            self.cancelPendingCloseLeavingWindowOpen()
                            return
                        }
                        chosenIndex = max(0, min(popup.indexOfSelectedItem, distinctRestored.count - 1))
                    }
                } else {
                    chosenIndex = 0
                }

                let chosenItem = distinctRestored[chosenIndex]
                let chosenDuplicates = duplicateCandidatesByDistinctIndex[chosenIndex].filter { $0.url != chosenItem.url }
                let remainingDistinct = distinctRestored.enumerated()
                    .filter { $0.offset != chosenIndex }
                    .map { $0.element }

                // H26-12, H28-11, R48 Host F-02 & R49 Host F-01: Preserve explicit session
                // diagnostics opt-out across EVERY restore selection, replace provisional metadata
                // with the chosen version's matching notes & diagnostics, and keep the parent
                // recovery gate active whenever any damaged sibling remains unreadable on disk.
                let preserveSessionDiagToggle = self.sessionDiagnosticsToggleModified
                let deferForDamagedSibling = !unreadableNames.isEmpty
                self.adoptLoadedSpillState(
                    chosenItem.state,
                    preserveLiveDiagToggle: preserveSessionDiagToggle,
                    replaceProvisionalMetadata: true,
                    deferCompletionForDamagedSibling: deferForDamagedSibling
                )
                self.hasUnresolvedLocalSnapshotFromOpen = false
                // H28-01: Replace (never accumulate!) adopted version mapping on full selection
                // change, and clear it completely for an unversioned choice!
                if let ver = chosenItem.state.stateVersion {
                    Self.activeEditorAdoptedSlotVersions[id] = [chosenItem.url.lastPathComponent: ver]
                } else {
                    Self.activeEditorAdoptedSlotVersions.removeValue(forKey: id)
                }
                self.hasProtectedUnreadableSpill = !unreadableNames.isEmpty
                if unreadableNames.isEmpty {
                    self.hadPriorUnreadableSpillFailure = false
                }
                self.materialEditFingerprintAtConflictOrUnreadable = nil
                self.hasLocalEditsDuringUnreadableOrConflict = false
                self.spillRecoveryIncident = nil
                self.spillRecoveryDraft = nil
                self.resourceSelectionRevision &+= 1
                self.invalidatePendingZIP(clearStatusMessage: false)
                // H24-04: Always retain chosen disk backing regardless of the 24 MiB RAM cache budget!
                self.adoptedBackingSpillOnDisk = (
                    filename: chosenItem.url.lastPathComponent,
                    state: chosenItem.state,
                    fileRevision: chosenItem.fileRevision
                )
                self.hasDirtyOriginFromProtectedDiskSpill = false
                self.pendingMissingBackingFilename = nil
                Self.incidentsWithSpillFiles.insert(id)

                let scheduleVerifiedDuplicateCleanup: () -> Void = {
                    guard !chosenDuplicates.isEmpty else { return }
                    let survivorURL = chosenItem.url
                    let survivorExpected = RetirableSpillIdentity(
                        stateVersion: chosenItem.state.stateVersion,
                        fileRevision: chosenItem.fileRevision
                    )
                    let useInterprocessLock = (reader == nil && remover == nil)
                    Self.enqueueSpillWork { [weak self] _ in
                        var divergedProtected: [String] = []
                        var failedRemovals: [PendingSiblingCleanupItem] = []
                        var survivorMissingOrChanged = false

                        let verifiedWork: () -> Void = {
                            // H26-04: Verify the retained survivor still exists and matches its
                            // captured identity BEFORE deleting any redundant duplicate!
                            let survivorStatus = Self.verifyRetirableSpillFile(
                                at: survivorURL,
                                expected: survivorExpected,
                                maxTotalBytes: maxTotal,
                                reader: reader
                            )
                            guard survivorStatus == .matches else {
                                survivorMissingOrChanged = true
                                for dup in chosenDuplicates {
                                    if case .restored = Self.loadSpillStateOnWorker(at: dup.url, maxTotalBytes: maxTotal, reader: reader) {
                                        divergedProtected.append(dup.url.lastPathComponent)
                                    }
                                }
                                return
                            }
                            for dup in chosenDuplicates {
                                let dupExpected = RetirableSpillIdentity(
                                    stateVersion: dup.stateVersion,
                                    fileRevision: dup.fileRevision
                                )
                                switch Self.verifyRetirableSpillFile(
                                    at: dup.url,
                                    expected: dupExpected,
                                    maxTotalBytes: maxTotal,
                                    reader: reader
                                ) {
                                case .absent:
                                    continue
                                case .divergedOrUnreadable:
                                    if case .restored = Self.loadSpillStateOnWorker(at: dup.url, maxTotalBytes: maxTotal, reader: reader) {
                                        divergedProtected.append(dup.url.lastPathComponent)
                                    } else {
                                        failedRemovals.append(PendingSiblingCleanupItem(
                                            url: dup.url,
                                            filename: dup.url.lastPathComponent,
                                            byteSize: dup.approximateByteSize,
                                            errorDescription: "Duplicate draft could not be verified before removal.",
                                            expectedStateVersion: dup.stateVersion,
                                            expectedFileRevision: dup.fileRevision,
                                            survivorURL: survivorURL,
                                            survivorExpectedStateVersion: survivorExpected.stateVersion,
                                            survivorExpectedFileRevision: survivorExpected.fileRevision
                                        ))
                                    }
                                    continue
                                case .matches:
                                    break
                                }
                                do {
                                    try effectiveRemover(dup.url)
                                } catch {
                                    if !Self.isNoSuchFileError(error) {
                                        failedRemovals.append(PendingSiblingCleanupItem(
                                            url: dup.url,
                                            filename: dup.url.lastPathComponent,
                                            byteSize: dup.approximateByteSize,
                                            errorDescription: error.localizedDescription,
                                            expectedStateVersion: dup.stateVersion,
                                            expectedFileRevision: dup.fileRevision,
                                            survivorURL: survivorURL,
                                            survivorExpectedStateVersion: survivorExpected.stateVersion,
                                            survivorExpectedFileRevision: survivorExpected.fileRevision
                                        ))
                                    }
                                }
                            }
                        }

                        do {
                            try Self.withInterprocessSpillLock(in: dir, enabled: useInterprocessLock) {
                                verifiedWork()
                            }
                        } catch {
                            failedRemovals = chosenDuplicates.map {
                                PendingSiblingCleanupItem(
                                    url: $0.url,
                                    filename: $0.url.lastPathComponent,
                                    byteSize: $0.approximateByteSize,
                                    errorDescription: error.localizedDescription,
                                    expectedStateVersion: $0.stateVersion,
                                    expectedFileRevision: $0.fileRevision,
                                    survivorURL: survivorURL,
                                    survivorExpectedStateVersion: survivorExpected.stateVersion,
                                    survivorExpectedFileRevision: survivorExpected.fileRevision
                                )
                            }
                        }

                        DispatchQueue.main.async {
                            if !divergedProtected.isEmpty {
                                var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                                rec.protectedFilenames.formUnion(divergedProtected)
                                Self.spillProtectionByIncident[id] = rec
                                Self.incidentsWithSpillFiles.insert(id)
                            }
                            if !failedRemovals.isEmpty {
                                Self.recordPendingSiblingCleanupItems(failedRemovals, for: id)
                            }
                            guard let self, !self.isClosed else { return }
                            if survivorMissingOrChanged {
                                if self.adoptedBackingSpillOnDisk?.filename == survivorURL.lastPathComponent {
                                    self.adoptedBackingSpillOnDisk = nil
                                    self.hasDirtyOriginFromProtectedDiskSpill = true
                                }
                            }
                            if !divergedProtected.isEmpty {
                                self.hasSpillConflict = true
                                self.presentConflictSpillRecovery(
                                    diskCount: divergedProtected.count + (survivorMissingOrChanged ? 0 : 1),
                                    hasUnsavedLocalEdit: survivorMissingOrChanged
                                )
                                self.setStatus(.key("Another saved draft version appeared on disk. Both versions were kept; choose Resolve Drafts… to reconcile them.", tone: .warning))
                            } else if !failedRemovals.isEmpty {
                                self.presentPendingSiblingCleanupRecoveryIfNeeded()
                                self.setStatus(.key("Your latest draft was saved, but an older temporary copy could not be removed from disk. Retry cleanup when ready.", tone: .warning))
                            }
                        }
                    }
                }

                if remainingDistinct.isEmpty {
                    self.hasSpillConflict = false
                    self.pendingPrimarySpillConflictState = nil
                    self.pendingSecondarySpillConflictState = nil
                    self.spillRecoveryMessageKey = nil
                    self.spillConflictBannerState = nil
                    self.protectedDiskSnapshotsOnOpen = []
                    if unreadableNames.isEmpty {
                        Self.spillProtectionByIncident.removeValue(forKey: id)
                    } else {
                        var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                        rec.protectedFilenames = unreadableNames
                        rec.lastError = firstUnreadableError ?? rec.lastError
                        Self.spillProtectionByIncident[id] = rec
                        Self.incidentsWithSpillFiles.insert(id)
                        self.presentUnreadableSpillRecovery(error: firstUnreadableError, isScanFailure: false)
                        // R48 Host F-02: Keep parent report gated with partial-recovery warning until
                        // the remaining damaged sibling is successfully read or explicitly discarded.
                        GeneralFeedbackDraftStore.shared.markRecoveredDraftRequiresVersionChoice(
                            for: id,
                            versionCount: 1,
                            hasDamagedSibling: true
                        )
                    }
                    Self.recordSpillSummary(Self.spillSummary(for: chosenItem.state), for: id, mergeWithExisting: false)
                    self.presentPendingSiblingCleanupRecoveryIfNeeded()
                    self.syncSpillRecoveryVisibility()
                    if unreadableNames.isEmpty {
                        self.setStatus(.key("Restored previous draft notes.", tone: .success))
                    } else {
                        self.setStatus(.key("A saved copy of this draft was loaded, but another saved copy on disk could not be read. Resolve the damaged copy before sending or exporting.", tone: .warning))
                    }
                    scheduleVerifiedDuplicateCleanup()
                    if unreadableNames.isEmpty {
                        self.resumePendingCloseIfReady()
                    } else {
                        self.cancelPendingCloseLeavingWindowOpen()
                    }
                } else {
                    let remainingNames = Set(remainingDistinct.map { $0.url.lastPathComponent }).union(unreadableNames)
                    Self.spillProtectionByIncident[id] = SpillProtectionRecord(
                        protectedFilenames: remainingNames,
                        lastError: firstUnreadableError
                    )
                    Self.recordSpillSummary(Self.spillSummary(for: chosenItem.state), for: id, mergeWithExisting: true)
                    self.protectedDiskSnapshotsOnOpen = remainingDistinct.map { ($0.url.lastPathComponent, $0.state) }
                    self.hasSpillConflict = true
                    self.pendingPrimarySpillConflictState = remainingDistinct.first?.state
                    self.pendingSecondarySpillConflictState = remainingDistinct.count >= 2 ? remainingDistinct.last?.state : nil
                    self.presentConflictSpillRecovery(diskCount: remainingDistinct.count, hasUnsavedLocalEdit: true)
                    if !unreadableNames.isEmpty {
                        GeneralFeedbackDraftStore.shared.markRecoveredDraftRequiresVersionChoice(
                            for: id,
                            versionCount: max(2, remainingDistinct.count + 1),
                            hasDamagedSibling: true
                        )
                    }
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.setStatus(.key("Restored selected draft. Other saved versions remain protected on disk until resolved or discarded.", tone: .warning))
                    scheduleVerifiedDuplicateCleanup()
                }
            }
        }
        activeSpillProbeWorkerID = workerID
        return .started
    }

    private func updateSpillFailureDisclosure() {
        let text = ErrorFeedback.alertDisclosure(includeDiagnostics: includeSpillFailureDiagnosticsCheckbox.state == .on)
        spillRecoveryDisclosureLabel.stringValue = text
        reportSpillFailureButton.setAccessibilityHelp(text)
    }

    private func updateOperationFailureDisclosure() {
        let text = ErrorFeedback.alertDisclosure(includeDiagnostics: includeFailureDiagnosticsCheckbox.state == .on)
        failureDisclosureLabel.stringValue = text
        reportFailureButton.setAccessibilityHelp(text)
    }

    @objc private func toggleSpillFailureDiagnostics() {
        spillRecoveryDraft?.includeDiagnostics = (includeSpillFailureDiagnosticsCheckbox.state == .on)
        updateSpillFailureDisclosure()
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

    private static func retirePreservedConflict(incidentID: UUID, recordID: UUID) {
        guard var list = unresolvedPreservedConflictsByIncident[incidentID] else { return }
        list.removeAll { $0.id == recordID }
        if list.isEmpty {
            unresolvedPreservedConflictsByIncident.removeValue(forKey: incidentID)
        } else {
            unresolvedPreservedConflictsByIncident[incidentID] = list
        }
    }

    @discardableResult
    private static func recordPreservedConflict(
        for incidentID: UUID,
        error: Error,
        defaultPreservedFilename: String,
        allowedFileTypes: [String]?,
        hostWindow: NSWindow?,
        presentDetached: Bool,
        stage: String = "material-plain-save"
    ) -> PreservedConflictRecord? {
        guard let pubErr = error as? DestinationPublicationError,
              let preservedURL = pubErr.preservedConflictFileURL else {
            return nil
        }
        let recordID = UUID()
        let isHidden = pubErr.isPreservedConflictHidden
        let recovery = IncidentNotice.makePreservedConflictRecovery(
            preservedURL: preservedURL,
            isHidden: isHidden,
            defaultFilename: defaultPreservedFilename,
            allowedFileTypes: allowedFileTypes,
            destinationProvider: FeedbackPanelStyle.isRunningUnderXCTest
                ? { Self.preservedConflictDestinationProviderForTesting?() }
                : Self.preservedConflictDestinationProviderForTesting,
            revealHandler: FeedbackPanelStyle.isRunningUnderXCTest
                ? { url in
                    if let h = Self.preservedConflictRevealHandlerForTesting {
                        h(url)
                    } else {
                        IncidentNotice.revealPreservedFileHandlerForTesting?(url)
                    }
                }
                : Self.preservedConflictRevealHandlerForTesting,
            hostWindow: hostWindow,
            onOutcome: { outcome in
                if case .success = outcome, isHidden {
                    DispatchQueue.main.async {
                        Self.retirePreservedConflict(incidentID: incidentID, recordID: recordID)
                        Self.retained[incidentID]?.syncPreservedConflictVisibility()
                    }
                }
            }
        )
        let record = PreservedConflictRecord(
            id: recordID,
            incidentID: incidentID,
            url: preservedURL,
            isHidden: isHidden,
            defaultFilename: defaultPreservedFilename,
            allowedFileTypes: allowedFileTypes,
            guidance: recovery.guidance,
            recoveryTitle: recovery.title,
            recoveryAction: recovery.action
        )
        var list = unresolvedPreservedConflictsByIncident[incidentID] ?? []
        list.removeAll { $0.url.standardizedFileURL.path == preservedURL.standardizedFileURL.path }
        list.append(record)
        unresolvedPreservedConflictsByIncident[incidentID] = list
        Self.preservedConflictObserverForTesting?(preservedURL, isHidden, recovery.title, recovery.action)
        Self.retained[incidentID]?.syncPreservedConflictVisibility()
        if presentDetached {
            if let presenter = Self.detachedPreservedConflictPresenterForTesting {
                presenter(record)
            } else if !FeedbackPanelStyle.isRunningUnderXCTest {
                let incident = ErrorFeedback.capture(.fileSave, error: error, stage: stage, useCachedPreferences: true)
                ErrorFeedback.present(
                    incident,
                    guidance: recovery.guidance,
                    recoveryTitle: recovery.title,
                    recovery: recovery.action
                )
            }
        }
        return record
    }

    private func syncPreservedConflictVisibility() {
        if let active = Self.unresolvedPreservedConflictsByIncident[draft.incident.id]?.last {
            preservedConflictButton.title = ErrorFeedback.text(active.recoveryTitle)
            preservedConflictButton.isHidden = false
            preservedConflictStack.isHidden = false
        } else {
            preservedConflictButton.isHidden = true
            preservedConflictStack.isHidden = true
        }
    }

    private func recordOperationFailure(_ incident: ErrorIncident, error: Error? = nil, defaultPreservedFilename: String = "Preserved-Copy.md", allowedFileTypes: [String]? = nil) {
        operationFailureRevision &+= 1
        lastFailureIncident = incident
        let failureDraft = IncidentDraft(incident)
        // Never include the selected material automatically when reporting a material-handling error (H10-49).
        failureDraft.includeDocument = false
        failureDraft.materialContext = nil
        failureDraft.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
        lastFailureDraft = failureDraft
        if let error,
           let record = Self.recordPreservedConflict(
               for: draft.incident.id,
               error: error,
               defaultPreservedFilename: defaultPreservedFilename,
               allowedFileTypes: allowedFileTypes,
               hostWindow: self.window,
               presentDetached: false,
               stage: incident.stage ?? "material-plain-save"
           ) {
            setStatus(.key(record.guidance, tone: .error))
        }
        syncPreservedConflictVisibility()
        updateOperationFailureDisclosure()
        failureControlsStack.isHidden = false
        statusBanner?.isHidden = false
        statusBanner?.applyTone(.error)
    }

    @objc private func activatePreservedConflictRecovery() {
        Self.unresolvedPreservedConflictsByIncident[draft.incident.id]?.last?.recoveryAction()
    }

    @objc private func dismissActivePreservedConflict() {
        guard let active = Self.unresolvedPreservedConflictsByIncident[draft.incident.id]?.last else { return }
        Self.retirePreservedConflict(incidentID: draft.incident.id, recordID: active.id)
        syncPreservedConflictVisibility()
    }

    private func clearOperationFailure() {
        lastFailureIncident = nil
        lastFailureDraft = nil
        failureControlsStack.isHidden = true
        // R44 Host F-06: Preserve any unresolved displaced-file rescue actions independently of
        // transient operation status; never hide `spillRecoveryBanner` or `preservedConflictStack`.
        syncPreservedConflictVisibility()
        syncStatusBannerTone()
        syncSpillRecoveryVisibility()
    }

    @objc private func toggleFailureDiagnostics() {
        lastFailureDraft?.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
        updateOperationFailureDisclosure()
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
        zipVerificationOperationID &+= 1
        activePrepareZIPWatchdog?.cancel()
        activePrepareZIPWatchdog = nil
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
        let busy = isChoosingDocument || isValidatingResources || isSpillRestoreInFlight || isSpillSaveInFlight || !hasCompletedInitialSpillProbe
        let hasSelection = activeSlot != nil && !busy
        saveButton.isEnabled = hasSelection && prepareZIPArbiter == nil && zipCommitArbiter == nil
        openPageButton.isEnabled = hasSelection
        showZIPButton.isEnabled = !busy && !isVerifyingZIPForReveal && packageURL != nil && packageDigestSHA256 != nil && packageSelectionRevision == resourceSelectionRevision
        retrySpillRestoreButton.isEnabled = !isSpillRestoreInFlight && !isSpillSaveInFlight
        syncSwitchAlternateSnapshotVisibilityAndAnnounce()
        // Keep Restore Previous Document available whenever a prior edited document is saved,
        // including across mode switches and cancelled pickers (H09).
        restoreDocumentButton.isHidden = (previousDocumentSlot == nil) || isChoosingDocument
    }

    var isSwitchAlternateSnapshotVisibleForTesting: Bool {
        !switchAlternateSnapshotButton.isHidden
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
        cancelPendingCloseLeavingWindowOpen()
        hasUserEditedLocalMaterials = true
        if hasProtectedUnreadableSpill || hasSpillConflict || isSpillRestoreInFlight || !hasCompletedInitialSpillProbe {
            hasLocalEditsDuringUnreadableOrConflict = true
        }
        rotateActiveSnapshotID()
        resourceSelectionRevision &+= 1
        // H-13: Reuse full cancellation + queued waiter withdrawal on edit (not just timer/UI cancel)
        // so superseded document reads and resource validations stop reading and vacate queued waiters.
        cancelActiveDocumentAndResourceOperations()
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
                    resources: [],
                    sourceFormat: .markdown,
                    windowScope: .full,
                    startLineOffset: 0,
                    startLineUnknown: false
                )
                setStatus(.fallbackKeptSeparate)
            }
            updateActionAvailability()
            updateFiles()
        } else {
            commitCurrentEditorText()
        }
        invalidatePendingZIP()
    }

    @objc private func toggleIncludeDiagnostics() {
        if hasCompletedInitialSpillProbe && !isSpillRestoreInFlight {
            cancelPendingCloseLeavingWindowOpen()
        }
        sessionDiagnosticsToggleModified = true
        provisionalDiagToggleRevision = nil
        draft.includeDiagnostics = include.state == .on
        draft.diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: draft.incident.id)
        draft.explicitDiagnosticsChoice = true
        Self.recordLiveSessionDiagnosticsToggle(
            for: draft.incident.id,
            includeDiagnostics: draft.includeDiagnostics,
            revision: draft.diagnosticsEditRevision
        )
        rotateActiveSnapshotID()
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

    private static func utf8Equal(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    private static func utf8EqualOptional(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case let (a?, b?): return a.utf8.elementsEqual(b.utf8)
        case (nil, nil): return true
        default: return false
        }
    }

    @discardableResult
    private func syncWithOutcome(from incoming: IncidentDraft) -> Bool {
        var stateChanged = false
        var effectiveZIPInputChanged = false
        let previousIncludeDiagnostics = draft.includeDiagnostics
        let previousNotes = draft.notes
        let previousCustomDiagnostics = draft.customDiagnostics

        // F-01 & R43 Host F-02: Capture the pre-merge maximum diagnostics edit revision across
        // active AND all retained alternates BEFORE mutating any snapshot. When no snapshot holds
        // a strictly newer revision than an explicit parent choice (`incoming.diagnosticsEditRevision >= preMergeMaxDiagEditRev`),
        // propagate that choice to EVERY older snapshot (`< incoming.diagnosticsEditRevision`) while
        // preserving any genuinely newer edits (`> incoming.diagnosticsEditRevision`).
        let preMergeMaxDiagEditRev = max(
            draft.diagnosticsEditRevision,
            retainedAlternates.map(\.diagnosticsEditRevision).max() ?? 0
        )
        let hasStrictlyOlderSnapshot = draft.diagnosticsEditRevision < incoming.diagnosticsEditRevision
            || retainedAlternates.contains { $0.diagnosticsEditRevision < incoming.diagnosticsEditRevision }
        let shouldPropagateGlobalExplicitDiag = incoming.explicitDiagnosticsChoice
            && incoming.diagnosticsEditRevision >= preMergeMaxDiagEditRev
            && hasStrictlyOlderSnapshot

        func propagateGlobalExplicitDiagnosticsAcrossAlternates() {
            guard shouldPropagateGlobalExplicitDiag else { return }
            for idx in retainedAlternates.indices where retainedAlternates[idx].diagnosticsEditRevision < incoming.diagnosticsEditRevision {
                if retainedAlternates[idx].includeDiagnostics != incoming.includeDiagnostics
                    || retainedAlternates[idx].diagnosticsEditRevision != incoming.diagnosticsEditRevision
                    || !retainedAlternates[idx].explicitDiagnosticsChoice {
                    retainedAlternates[idx].includeDiagnostics = incoming.includeDiagnostics
                    retainedAlternates[idx].diagnosticsEditRevision = incoming.diagnosticsEditRevision
                    retainedAlternates[idx].explicitDiagnosticsChoice = true
                    stateChanged = true
                }
            }
        }

        // H-01, F-01 & F-02: When retained alternates exist, resolve parent ownership explicitly via
        // `liveParentOwnerSnapshotID` (falling back ONLY to an unambiguous exact match for legacy
        // snapshots) so parent A NEVER overwrites active B or an unrelated third alternate C!
        if !retainedAlternates.isEmpty {
            enum ParentOwnerLocation {
                case active
                case alternate(Int)
                case unknown
            }
            let ownerLocation: ParentOwnerLocation = {
                if let ownerID = liveParentOwnerSnapshotID {
                    if ownerID == activeSnapshotID {
                        return .active
                    }
                    if let altIdx = retainedAlternates.firstIndex(where: { $0.id == ownerID }) {
                        return .alternate(altIdx)
                    }
                }
                // Legacy state without explicit owner ID: accept ONLY an unambiguous exact match.
                let activeExact = Self.utf8Equal(draft.notes, incoming.notes)
                    && Self.utf8EqualOptional(draft.customDiagnostics, incoming.customDiagnostics)
                    && draft.textEditRevision == incoming.textEditRevision
                    && draft.diagnosticsContentRevision == incoming.diagnosticsContentRevision
                let matchingAltIndices = retainedAlternates.indices.filter { idx in
                    let alt = retainedAlternates[idx]
                    return Self.utf8Equal(alt.notes, incoming.notes)
                        && Self.utf8EqualOptional(alt.customDiagnostics, incoming.customDiagnostics)
                        && alt.textEditRevision == incoming.textEditRevision
                        && alt.diagnosticsContentRevision == incoming.diagnosticsContentRevision
                }
                if activeExact && matchingAltIndices.isEmpty {
                    liveParentOwnerSnapshotID = activeSnapshotID
                    return .active
                }
                if !activeExact && matchingAltIndices.count == 1 {
                    let idx = matchingAltIndices[0]
                    liveParentOwnerSnapshotID = retainedAlternates[idx].id
                    return .alternate(idx)
                }
                return .unknown
            }()

            switch ownerLocation {
            case .alternate(let altIdx):
                var alt = retainedAlternates[altIdx]
                if incoming.textEditRevision > alt.textEditRevision {
                    alt.notes = incoming.notes
                    alt.textEditRevision = incoming.textEditRevision
                    alt.notesCopiedFromParent = true
                    stateChanged = true
                }
                if incoming.diagnosticsContentRevision > alt.diagnosticsContentRevision {
                    alt.customDiagnostics = incoming.customDiagnostics
                    alt.diagnosticsContentRevision = incoming.diagnosticsContentRevision
                    alt.userEditedDiagnostics = incoming.userEditedDiagnostics
                    stateChanged = true
                } else if incoming.userEditedDiagnostics && incoming.diagnosticsContentRevision >= alt.diagnosticsContentRevision {
                    alt.userEditedDiagnostics = true
                }
                if incoming.diagnosticsEditRevision > alt.diagnosticsEditRevision {
                    alt.includeDiagnostics = incoming.includeDiagnostics
                    alt.diagnosticsEditRevision = incoming.diagnosticsEditRevision
                    alt.explicitDiagnosticsChoice = alt.explicitDiagnosticsChoice || incoming.explicitDiagnosticsChoice
                    stateChanged = true
                }
                retainedAlternates[altIdx] = alt

                if shouldPropagateGlobalExplicitDiag {
                    if draft.includeDiagnostics != incoming.includeDiagnostics ||
                        draft.diagnosticsEditRevision != incoming.diagnosticsEditRevision ||
                        !draft.explicitDiagnosticsChoice {
                        draft.includeDiagnostics = incoming.includeDiagnostics
                        draft.diagnosticsEditRevision = incoming.diagnosticsEditRevision
                        draft.explicitDiagnosticsChoice = true
                        provisionalDiagToggleRevision = nil
                        sessionDiagnosticsToggleModified = true
                        Self.recordLiveSessionDiagnosticsToggle(
                            for: draft.incident.id,
                            includeDiagnostics: draft.includeDiagnostics,
                            revision: draft.diagnosticsEditRevision
                        )
                        stateChanged = true
                        effectiveZIPInputChanged = true
                    }
                    propagateGlobalExplicitDiagnosticsAcrossAlternates()
                }
                include.state = draft.includeDiagnostics ? .on : .off
                if effectiveZIPInputChanged {
                    invalidatePendingZIP()
                }
                return stateChanged

            case .unknown:
                // Ownership is unknown across multiple legacy versions: NEVER overwrite active B
                // or unrelated alternate C; still propagate strictly newer explicit privacy consent
                // and preserve distinct conflicting parent edits as a separate alternate.
                let hasDistinctParentContent =
                    (!incoming.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || incoming.userEditedDiagnostics)
                    && !(Self.utf8Equal(draft.notes, incoming.notes) && Self.utf8EqualOptional(draft.customDiagnostics, incoming.customDiagnostics))
                    && !retainedAlternates.contains {
                        Self.utf8Equal($0.notes, incoming.notes) && Self.utf8EqualOptional($0.customDiagnostics, incoming.customDiagnostics)
                    }
                if hasDistinctParentContent {
                    let newOwnerID = UUID()
                    let newAlt = RetainedConflictSnapshot(
                        id: newOwnerID,
                        sampleSlot: MaterialSlot(text: "", originalURL: nil, provenance: "user-edited-fallback-sample", displayName: nil, resources: []),
                        documentSlot: nil,
                        previousDocumentSlot: nil,
                        activeModeIndex: 0,
                        includeDiagnostics: incoming.includeDiagnostics,
                        diagnosticsEditRevision: incoming.diagnosticsEditRevision,
                        diagnosticsContentRevision: incoming.diagnosticsContentRevision,
                        explicitDiagnosticsChoice: incoming.explicitDiagnosticsChoice,
                        userEditedDiagnostics: incoming.userEditedDiagnostics,
                        customDiagnostics: incoming.customDiagnostics,
                        notes: incoming.notes,
                        textEditRevision: incoming.textEditRevision,
                        notesCopiedFromParent: true
                    )
                    retainedAlternates.append(newAlt)
                    liveParentOwnerSnapshotID = newOwnerID
                    stateChanged = true
                }
                if shouldPropagateGlobalExplicitDiag {
                    if draft.includeDiagnostics != incoming.includeDiagnostics ||
                        draft.diagnosticsEditRevision != incoming.diagnosticsEditRevision ||
                        !draft.explicitDiagnosticsChoice {
                        draft.includeDiagnostics = incoming.includeDiagnostics
                        draft.diagnosticsEditRevision = incoming.diagnosticsEditRevision
                        draft.explicitDiagnosticsChoice = true
                        provisionalDiagToggleRevision = nil
                        sessionDiagnosticsToggleModified = true
                        Self.recordLiveSessionDiagnosticsToggle(
                            for: draft.incident.id,
                            includeDiagnostics: draft.includeDiagnostics,
                            revision: draft.diagnosticsEditRevision
                        )
                        stateChanged = true
                        effectiveZIPInputChanged = true
                    }
                    propagateGlobalExplicitDiagnosticsAcrossAlternates()
                }
                include.state = draft.includeDiagnostics ? .on : .off
                if effectiveZIPInputChanged {
                    invalidatePendingZIP()
                }
                return stateChanged

            case .active:
                // Active snapshot owns the live parent; fall through to standard active merge and
                // also propagate any strictly newer explicit privacy consent to alternates below.
                break
            }
        }

        // H22-37: Compare byte-bearing notes and diagnostics via UTF-8 equality so NFC/NFD edits
        // are never collapsed by Swift string equality.
        if incoming.textEditRevision > draft.textEditRevision ||
            (draft.textEditRevision == 0 && incoming.textEditRevision == 0 && !Self.utf8Equal(incoming.notes, draft.notes) && !incoming.notes.isEmpty) {
            if !Self.utf8Equal(draft.notes, incoming.notes) || draft.textEditRevision != incoming.textEditRevision {
                draft.notes = incoming.notes
                draft.textEditRevision = max(draft.textEditRevision, incoming.textEditRevision)
                activeNotesCopiedFromParent = true
                provisionalNotesRevision = nil
                stateChanged = true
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
                let toggledInclusion = (draft.includeDiagnostics != incoming.includeDiagnostics)
                    || (incoming.explicitDiagnosticsChoice && incoming.diagnosticsEditRevision > draft.diagnosticsEditRevision)
                draft.includeDiagnostics = incoming.includeDiagnostics
                draft.diagnosticsEditRevision = max(draft.diagnosticsEditRevision, incoming.diagnosticsEditRevision)
                draft.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice || incoming.explicitDiagnosticsChoice
                provisionalDiagToggleRevision = nil
                // H-03: Track live session diagnostics toggle choices arriving from the parent
                // report window too so Keep Both promotes them above older disk revisions.
                if toggledInclusion {
                    sessionDiagnosticsToggleModified = true
                    Self.recordLiveSessionDiagnosticsToggle(
                        for: draft.incident.id,
                        includeDiagnostics: draft.includeDiagnostics,
                        revision: draft.diagnosticsEditRevision
                    )
                }
                stateChanged = true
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
            shouldAdoptDiagnosticsContent = !Self.utf8EqualOptional(incoming.customDiagnostics, draft.customDiagnostics)
        } else {
            shouldAdoptDiagnosticsContent = false
        }
        if shouldAdoptDiagnosticsContent {
            if !Self.utf8EqualOptional(draft.customDiagnostics, incoming.customDiagnostics) ||
                draft.diagnosticsContentRevision != incoming.diagnosticsContentRevision ||
                draft.userEditedDiagnostics != incoming.userEditedDiagnostics {
                draft.customDiagnostics = incoming.customDiagnostics
                draft.diagnosticsContentRevision = max(draft.diagnosticsContentRevision, incoming.diagnosticsContentRevision)
                draft.userEditedDiagnostics = incoming.userEditedDiagnostics
                provisionalDiagContentRevision = nil
                stateChanged = true
            }
        } else if incoming.userEditedDiagnostics && incoming.diagnosticsContentRevision >= draft.diagnosticsContentRevision {
            draft.userEditedDiagnostics = true
        }
        // Only invalidate a prepared/saved ZIP when effective ZIP export inputs actually change:
        // when `includeDiagnostics` is off, `saveZIP` passes `diagnostics: ""`, so delayed background
        // diagnostic summaries or notes updates must NOT cancel a running ZIP write or hide Show ZIP (H21-06, H22-37).
        if draft.includeDiagnostics != previousIncludeDiagnostics {
            effectiveZIPInputChanged = true
        } else if draft.includeDiagnostics {
            if !Self.utf8Equal(draft.notes, previousNotes) || !Self.utf8EqualOptional(draft.customDiagnostics, previousCustomDiagnostics) {
                effectiveZIPInputChanged = true
            }
        }
        if !retainedAlternates.isEmpty {
            propagateGlobalExplicitDiagnosticsAcrossAlternates()
        }
        include.state = draft.includeDiagnostics ? .on : .off
        if effectiveZIPInputChanged {
            invalidatePendingZIP()
        }
        return stateChanged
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

    func selectModeForTesting(_ index: Int) {
        mode.selectItem(at: max(0, min(index, 1)))
        changeMaterialMode()
    }

    /// Cancels any active document-choose or resource-validation operation and its watchdog,
    /// clearing busy flags so mode changes, previous-document restores, and saved-draft switches
    /// never carry stale waits or timeouts onto the newly selected draft (H10-47, H34-11).
    private func cancelActiveDocumentAndResourceOperations() {
        validatingResourceSelectionRevision = nil
        activeResourceValidationWatchdog?.cancel()
        activeResourceValidationWatchdog = nil
        // H-13: Cancel active physical workers cooperatively and withdraw queued slot waiters
        // on edit, mode switch, and draft switch (slots still release only when workers exit).
        activeResourceValidationCancelFlag?.cancel()
        activeResourceValidationCancelFlag = nil
        if let resWaiter = pendingResourceSlotWaiterID {
            pendingResourceSlotWaiterID = nil
            Self.cancelQueuedMaterialReadSlotWaiter(resWaiter)
        }
        pendingCoalescedResourceValidation = nil
        activeDocumentChooseCancelFlag?.cancel()
        activeDocumentChooseCancelFlag = nil
        if let docWaiter = pendingDocumentSlotWaiterID {
            pendingDocumentSlotWaiterID = nil
            Self.cancelQueuedMaterialReadSlotWaiter(docWaiter)
        }
        pendingCoalescedDocumentURL = nil
        if isChoosingDocument || activeDocumentChooseWatchdog != nil {
            isChoosingDocument = false
            activeDocumentChooseToken &+= 1
            activeDocumentChooseWatchdog?.cancel()
            activeDocumentChooseWatchdog = nil
            clearBusyDocumentStatus()
        }
    }

    @objc private func changeMaterialMode() {
        cancelPendingCloseLeavingWindowOpen()
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        cancelActiveDocumentAndResourceOperations()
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
        cancelPendingCloseLeavingWindowOpen()
        // Commit any unsaved edits in the currently active sample/editor before restoring the prior document (H5-07).
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        cancelActiveDocumentAndResourceOperations()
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

    private func commitChosenDocumentResult(
        _ result: Result<FeedbackReproduction.Snapshot, Error>,
        url: URL,
        preclassifiedReason: IncidentReason? = nil
    ) {
        switch result {
        case .success(let snapshot):
            let newSlot = MaterialSlot(
                text: snapshot.source,
                originalURL: url,
                provenance: "selected-at-report-time",
                displayName: url.lastPathComponent,
                resources: [],
                sourceFormat: FeedbackDocumentFormat.infer(from: url, displayName: url.lastPathComponent),
                windowScope: .full,
                startLineOffset: 0,
                startLineUnknown: false
            )
            // Preserve any distinct displaced document (using exact UTF-8 byte equality so NFC/NFD
            // variants at the same URL are never collapsed, H22-37) and ensure Switch Saved Draft
            // visibility updates immediately on success (H21-01, H22-36).
            if let existing = documentSlot,
               (!existing.text.isEmpty || !existing.resources.isEmpty),
               !existing.matchesExactBytes(of: newSlot) {
                if let displacedPrevious = previousDocumentSlot,
                   !displacedPrevious.matchesExactBytes(of: existing),
                   (!displacedPrevious.text.isEmpty || !displacedPrevious.resources.isEmpty) {
                    let archivedSnapshot = RetainedConflictSnapshot(
                        id: UUID(),
                        sampleSlot: sampleSlot,
                        documentSlot: displacedPrevious,
                        previousDocumentSlot: nil,
                        activeModeIndex: 1,
                        includeDiagnostics: draft.includeDiagnostics,
                        diagnosticsEditRevision: draft.diagnosticsEditRevision,
                        diagnosticsContentRevision: draft.diagnosticsContentRevision,
                        explicitDiagnosticsChoice: draft.explicitDiagnosticsChoice,
                        userEditedDiagnostics: draft.userEditedDiagnostics,
                        customDiagnostics: draft.customDiagnostics,
                        notes: draft.notes,
                        textEditRevision: draft.textEditRevision,
                        notesCopiedFromParent: true
                    )
                    if !retainedAlternates.contains(where: { $0.documentSlot.map { $0.matchesExactBytes(of: displacedPrevious) } ?? false }) {
                        retainedAlternates.append(archivedSnapshot)
                    }
                }
                previousDocumentSlot = existing
            }
            documentSlot = newSlot
            activeModeIndex = 1
            mode.selectItem(at: 1)
            source.string = snapshot.source
            hasUserEditedLocalMaterials = true
            rotateActiveSnapshotID()
            resourceSelectionRevision &+= 1
            clearOperationFailure()
            setStatus(.key("This is the file selected now, not a verified snapshot from the failure."))
            syncSpillRecoveryVisibility()
            updateActionAvailability()
            updateFiles()
        case .failure(let error):
            // Preserve any already-occupied `previousDocumentSlot` inside `retainedAlternates`
            // before displacing it so a second failed document choice after a fallback paste never
            // destroys an earlier edited document or its selected resources (H20-01, H22-37).
            if let existing = documentSlot {
                if let displacedPrevious = previousDocumentSlot, !displacedPrevious.matchesExactBytes(of: existing) {
                    let archivedSnapshot = RetainedConflictSnapshot(
                        id: UUID(),
                        sampleSlot: sampleSlot,
                        documentSlot: displacedPrevious,
                        previousDocumentSlot: nil,
                        activeModeIndex: 1,
                        includeDiagnostics: draft.includeDiagnostics,
                        diagnosticsEditRevision: draft.diagnosticsEditRevision,
                        diagnosticsContentRevision: draft.diagnosticsContentRevision,
                        explicitDiagnosticsChoice: draft.explicitDiagnosticsChoice,
                        userEditedDiagnostics: draft.userEditedDiagnostics,
                        customDiagnostics: draft.customDiagnostics,
                        notes: draft.notes,
                        textEditRevision: draft.textEditRevision,
                        notesCopiedFromParent: true
                    )
                    if !retainedAlternates.contains(where: { $0.documentSlot.map { $0.matchesExactBytes(of: displacedPrevious) } ?? false }) {
                        retainedAlternates.append(archivedSnapshot)
                    }
                }
                previousDocumentSlot = existing
            }
            documentSlot = nil
            activeModeIndex = 1
            mode.selectItem(at: 1)
            source.string = ""
            setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
            // Capture safe material-read incident without performing synchronous filesystem probes on main (H10-49, H-12).
            let resolvedReason = preclassifiedReason ?? DocumentOpenSupport.failureReason(for: error, url: nil)
            let incident = ErrorFeedback.capture(
                DocumentOpenSupport.failureKind(for: error),
                error: error,
                reason: resolvedReason,
                stage: "material-read",
                useCachedPreferences: true
            )
            recordOperationFailure(incident)
            syncSpillRecoveryVisibility()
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
        commitChosenDocumentResult(Result<FeedbackReproduction.Snapshot, Error> { try FeedbackReproduction.document(url) }, url: url, preclassifiedReason: nil)
    }

    /// Exposed internally for deterministic testing of async document replacement races (H6-05).
    func beginChooseDocumentForTesting(_ url: URL) {
        beginChooseDocument(url)
    }

    private func beginChooseDocument(_ url: URL) {
        // Read user-chosen replacement document off the main thread with a bounded operation
        // deadline so slow volumes cannot freeze or leave the window unclosable (H5-12, H6-05, H22-41, H22-42).
        cancelPendingCloseLeavingWindowOpen()
        commitCurrentEditorText()
        activeDocumentChooseCancelFlag?.cancel()
        activeDocumentChooseCancelFlag = nil
        if let prevDocWaiter = pendingDocumentSlotWaiterID {
            pendingDocumentSlotWaiterID = nil
            Self.cancelQueuedMaterialReadSlotWaiter(prevDocWaiter)
        }
        pendingCoalescedDocumentURL = nil
        isChoosingDocument = true
        validatingResourceSelectionRevision = nil
        activeResourceValidationCancelFlag?.cancel()
        activeResourceValidationCancelFlag = nil
        if let prevResWaiter = pendingResourceSlotWaiterID {
            pendingResourceSlotWaiterID = nil
            Self.cancelQueuedMaterialReadSlotWaiter(prevResWaiter)
        }
        pendingCoalescedResourceValidation = nil
        activeResourceValidationWatchdog?.cancel()
        activeResourceValidationWatchdog = nil
        activeDocumentChooseToken &+= 1
        let chooseToken = activeDocumentChooseToken
        busyDocumentStatusToken = chooseToken
        resourceSelectionRevision &+= 1
        let capturedRev = resourceSelectionRevision
        invalidatePendingZIP(clearStatusMessage: false)
        updateActionAvailability()
        setStatus(.preparingDocument)
        let cancelFlag = MaterialReadCancelFlag()
        activeDocumentChooseCancelFlag = cancelFlag
        activeDocumentChooseWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.activeDocumentChooseToken == chooseToken, self.isChoosingDocument else { return }
            cancelFlag.cancel()
            if self.activeDocumentChooseCancelFlag === cancelFlag {
                self.activeDocumentChooseCancelFlag = nil
            }
            if let waiterID = self.pendingDocumentSlotWaiterID {
                self.pendingDocumentSlotWaiterID = nil
                Self.cancelQueuedMaterialReadSlotWaiter(waiterID)
            }
            self.pendingCoalescedDocumentURL = nil
            self.activeDocumentChooseToken &+= 1
            self.isChoosingDocument = false
            self.clearBusyDocumentStatus(forToken: chooseToken)
            self.cancelPendingCloseLeavingWindowOpen()
            self.setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: timeoutErr, reason: .operationFailed, stage: "material-read", useCachedPreferences: true))
            self.updateActionAvailability()
        }
        activeDocumentChooseWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: watchdog)

        let readerWithCancel = documentReaderWithCancelForTesting
        let legacyReader = documentReaderForTesting
        func launchDocumentReadWorker(for targetURL: URL) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { Self.releaseMaterialReadSlot() }
                let result = Result<FeedbackReproduction.Snapshot, Error> {
                    if cancelFlag.isCancelled { throw CancellationError() }
                    if let readerWithCancel {
                        return try readerWithCancel(targetURL, { cancelFlag.isCancelled })
                    }
                    if let legacyReader {
                        return try legacyReader(targetURL)
                    }
                    return try FeedbackReproduction.document(targetURL, shouldCancel: { cancelFlag.isCancelled })
                }
                // H-12: Classify document read errors OFF-MAIN before hopping to MainActor so a
                // stalled volume never blocks the UI thread in `DocumentOpenSupport.failureReason`.
                let offMainReason: IncidentReason?
                if case .failure(let readErr) = result, !cancelFlag.isCancelled {
                    offMainReason = DocumentOpenSupport.failureReason(for: readErr, url: targetURL)
                } else {
                    offMainReason = nil
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard self.activeDocumentChooseToken == chooseToken else { return }
                    self.activeDocumentChooseWatchdog?.cancel()
                    self.activeDocumentChooseWatchdog = nil
                    if self.activeDocumentChooseCancelFlag === cancelFlag {
                        self.activeDocumentChooseCancelFlag = nil
                    }
                    self.isChoosingDocument = false
                    self.clearBusyDocumentStatus(forToken: chooseToken)
                    guard !self.isClosed, self.resourceSelectionRevision == capturedRev else {
                        // H22-42: A stale document read must NEVER auto-close a resumed editing session!
                        self.cancelPendingCloseLeavingWindowOpen()
                        self.updateActionAvailability()
                        return
                    }
                    let hadUntouchedPendingClose = self.pendingCloseAfterBusyOperation
                        && (self.pendingCloseFingerprint == nil || self.pendingCloseFingerprint == self.currentPersistedEditFingerprint())
                    self.invalidatePendingZIP(clearStatusMessage: false)
                    self.commitChosenDocumentResult(result, url: targetURL, preclassifiedReason: offMainReason)
                    if hadUntouchedPendingClose && self.lastFailureIncident == nil {
                        self.pendingCloseFingerprint = self.currentPersistedEditFingerprint()
                        self.resumePendingCloseIfReady()
                    } else {
                        self.cancelPendingCloseLeavingWindowOpen()
                    }
                }
            }
        }

        pendingCoalescedDocumentURL = url
        switch Self.acquireOrQueueMaterialReadSlot(onGranted: { [weak self] in
            guard let self,
                  !self.isClosed,
                  self.activeDocumentChooseToken == chooseToken,
                  self.isChoosingDocument,
                  let coalescedURL = self.pendingCoalescedDocumentURL else {
                // H-05: A cancelled/closed recipient MUST pass the transferred slot onward!
                Self.releaseMaterialReadSlot()
                return
            }
            self.pendingDocumentSlotWaiterID = nil
            self.pendingCoalescedDocumentURL = nil
            launchDocumentReadWorker(for: coalescedURL)
        }) {
        case .acquired:
            pendingCoalescedDocumentURL = nil
            launchDocumentReadWorker(for: url)
        case .queued(let waiterID):
            pendingDocumentSlotWaiterID = waiterID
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
        cancelPendingCloseLeavingWindowOpen()
        commitCurrentEditorText()
        guard activeModeIndex == 1, let doc = documentSlot, let originalURL = doc.originalURL else {
            setStatus(.key("Choose a document first to resolve its referenced resources."))
            completion?(false)
            return
        }
        activeResourceValidationCancelFlag?.cancel()
        activeResourceValidationCancelFlag = nil
        if let prevResWaiter = pendingResourceSlotWaiterID {
            pendingResourceSlotWaiterID = nil
            Self.cancelQueuedMaterialReadSlotWaiter(prevResWaiter)
        }
        pendingCoalescedResourceValidation = nil
        resourceSelectionRevision &+= 1
        let capturedSelectionRev = resourceSelectionRevision
        validatingResourceSelectionRevision = capturedSelectionRev
        // H29-12: Capture whether a ZIP was already prepared/active BEFORE clearing it for
        // validation so choosing a different valid resource set still replaces the stale
        // "Saved ZIP..." success banner with the selection-changed warning!
        let hadPreparedOrActiveZIPBeforeValidation = (prepareZIPArbiter != nil) || (zipCommitArbiter != nil) || (packageURL != nil)
        invalidatePendingZIP(clearStatusMessage: false)
        updateActionAvailability()
        // H24-17, H35-12 & H-05: Once-only settlement gate per validation attempt, cooperative cancellation
        // across chunks/files, and atomic process-bounded worker slot pool with cancellable waiters!
        let cancelFlag = MaterialReadCancelFlag()
        activeResourceValidationCancelFlag = cancelFlag
        var attemptSettled = false
        activeResourceValidationWatchdog?.cancel()
        let validationWatchdog = DispatchWorkItem { [weak self] in
            guard !attemptSettled else { return }
            attemptSettled = true
            cancelFlag.cancel()
            guard let self, !self.isClosed, self.validatingResourceSelectionRevision == capturedSelectionRev else {
                completion?(false)
                return
            }
            if self.activeResourceValidationCancelFlag === cancelFlag {
                self.activeResourceValidationCancelFlag = nil
            }
            if let waiterID = self.pendingResourceSlotWaiterID {
                self.pendingResourceSlotWaiterID = nil
                Self.cancelQueuedMaterialReadSlotWaiter(waiterID)
            }
            self.pendingCoalescedResourceValidation = nil
            self.validatingResourceSelectionRevision = nil
            self.resourceSelectionRevision &+= 1
            if self.pendingCloseOwnerValidationRevision == capturedSelectionRev {
                self.cancelPendingCloseLeavingWindowOpen()
            }
            self.setStatus(.key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", tone: .error))
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: timeoutErr, reason: .operationFailed, stage: "material-validate", useCachedPreferences: true))
            self.updateActionAvailability()
            completion?(false)
        }
        activeResourceValidationWatchdog = validationWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: validationWatchdog)

        let text = doc.text
        let incidentID = draft.incident.id
        let validatorWithCancel = resourceValidatorWithCancelForTesting
        func launchResourceValidationWorker(urls targetURLs: [URL], customValidator: ((String, URL, [URL], UUID) -> Bool)?) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { Self.releaseMaterialReadSlot() }
                let valid: Bool
                if cancelFlag.isCancelled {
                    valid = false
                } else if let validatorWithCancel {
                    valid = validatorWithCancel(text, originalURL, targetURLs, incidentID, { cancelFlag.isCancelled })
                } else if let customValidator {
                    valid = customValidator(text, originalURL, targetURLs, incidentID)
                } else {
                    valid = (try? FeedbackReproduction.prepare(
                        source: text,
                        mode: "document",
                        diagnostics: "",
                        incident: incidentID,
                        originalURL: originalURL,
                        resources: targetURLs,
                        shouldCancel: { cancelFlag.isCancelled }
                    )) != nil
                }
                DispatchQueue.main.async {
                    guard !attemptSettled else { return }
                    attemptSettled = true
                    guard let self else {
                        completion?(false)
                        return
                    }
                    if self.validatingResourceSelectionRevision == capturedSelectionRev {
                        self.activeResourceValidationWatchdog?.cancel()
                        self.activeResourceValidationWatchdog = nil
                        if self.activeResourceValidationCancelFlag === cancelFlag {
                            self.activeResourceValidationCancelFlag = nil
                        }
                        self.validatingResourceSelectionRevision = nil
                    }
                    guard !self.isClosed,
                          self.resourceSelectionRevision == capturedSelectionRev,
                          self.activeModeIndex == 1,
                          var currentDoc = self.documentSlot,
                          currentDoc.originalURL == originalURL else {
                        // H22-42 & H24-17: Only cancel a deferred close owned by THIS validation attempt!
                        if self.pendingCloseOwnerValidationRevision == capturedSelectionRev {
                            self.cancelPendingCloseLeavingWindowOpen()
                        }
                        self.updateActionAvailability()
                        completion?(false)
                        return
                    }
                    let hadUntouchedPendingClose = self.pendingCloseAfterBusyOperation
                        && (self.pendingCloseOwnerValidationRevision == nil || self.pendingCloseOwnerValidationRevision == capturedSelectionRev)
                        && (self.pendingCloseFingerprint == nil || self.pendingCloseFingerprint == self.currentPersistedEditFingerprint())
                    if valid {
                        let hadZIP = hadPreparedOrActiveZIPBeforeValidation || (self.zipCommitArbiter != nil) || (self.packageURL != nil)
                        currentDoc.resources = targetURLs
                        self.documentSlot = currentDoc
                        self.hasUserEditedLocalMaterials = true
                        self.rotateActiveSnapshotID()
                        self.resourceSelectionRevision &+= 1
                        self.clearOperationFailure()
                        self.invalidatePendingZIP()
                        if hadZIP {
                            self.setStatus(.key("Selection changed. Save a new ZIP before attaching it on GitHub."))
                        } else if case .key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", _) = self.currentStatusKind {
                            self.setStatus(.none)
                        }
                        self.updateFiles()
                        self.updateActionAvailability()
                        if hadUntouchedPendingClose {
                            self.pendingCloseFingerprint = self.currentPersistedEditFingerprint()
                            self.resumePendingCloseIfReady()
                        } else if self.pendingCloseOwnerValidationRevision == capturedSelectionRev {
                            self.cancelPendingCloseLeavingWindowOpen()
                        }
                        completion?(true)
                    } else {
                        self.setStatus(.key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", tone: .error))
                        self.recordOperationFailure(ErrorFeedback.capture(.fileRead, reason: .invalidInput, stage: "material-validate", useCachedPreferences: true))
                        if self.pendingCloseOwnerValidationRevision == capturedSelectionRev {
                            self.cancelPendingCloseLeavingWindowOpen()
                        }
                        self.updateActionAvailability()
                        completion?(false)
                    }
                }
            }
        }

        pendingCoalescedResourceValidation = (urls: selectedURLs, validator: validator, completion: completion)
        switch Self.acquireOrQueueMaterialReadSlot(onGranted: { [weak self] in
            guard let self,
                  !self.isClosed,
                  self.validatingResourceSelectionRevision == capturedSelectionRev,
                  let queued = self.pendingCoalescedResourceValidation else {
                // H-05: A cancelled/closed recipient MUST pass the transferred slot onward!
                Self.releaseMaterialReadSlot()
                return
            }
            self.pendingResourceSlotWaiterID = nil
            self.pendingCoalescedResourceValidation = nil
            launchResourceValidationWorker(urls: queued.urls, customValidator: queued.validator)
        }) {
        case .acquired:
            pendingCoalescedResourceValidation = nil
            launchResourceValidationWorker(urls: selectedURLs, customValidator: validator)
        case .queued(let waiterID):
            pendingResourceSlotWaiterID = waiterID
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
        cancelPendingCloseLeavingWindowOpen()
        let hadZIP = (zipCommitArbiter != nil) || (packageURL != nil)
        resourceSelectionRevision &+= 1
        validatingResourceSelectionRevision = nil
        activeResourceValidationCancelFlag?.cancel()
        activeResourceValidationCancelFlag = nil
        if let waiterID = pendingResourceSlotWaiterID {
            pendingResourceSlotWaiterID = nil
            Self.cancelQueuedMaterialReadSlotWaiter(waiterID)
        }
        pendingCoalescedResourceValidation = nil
        activeResourceValidationWatchdog?.cancel()
        activeResourceValidationWatchdog = nil
        if isChoosingDocument {
            isChoosingDocument = false
            activeDocumentChooseCancelFlag?.cancel()
            activeDocumentChooseCancelFlag = nil
            if let waiterID = pendingDocumentSlotWaiterID {
                pendingDocumentSlotWaiterID = nil
                Self.cancelQueuedMaterialReadSlotWaiter(waiterID)
            }
            pendingCoalescedDocumentURL = nil
            activeDocumentChooseToken &+= 1
            activeDocumentChooseWatchdog?.cancel()
            activeDocumentChooseWatchdog = nil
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

    private enum PostPublishZIPVerifyOutcome: Equatable {
        case verified
        case mismatchOrUnavailable
        case timedOut
    }

    private struct ZIPPostPublishVerificationError: Error {
        let timedOut: Bool
        init(timedOut: Bool = false) { self.timedOut = timedOut }
        var reportedError: Error {
            timedOut ? NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)) : CocoaError(.fileReadCorruptFile)
        }
    }

    /// R46 Host F-01 & R54 Host F-02: Verifies that a published ZIP file on disk still matches
    /// both the writer's verified `FileRevisionSnapshot` (non-nil) and the exact staged SHA-256
    /// digest within the bounded archive limit, cooperating with cancellation and optional test readers.
    private static func verifyPublishedZIPBytes(
        at url: URL,
        expectedDigest: String,
        publishedRevision: BoundedFileReader.FileRevisionSnapshot?,
        shouldCancel: (() -> Bool)? = nil,
        readerOverride: ((URL, @escaping () -> Bool) throws -> Data)? = nil
    ) -> Bool {
        if shouldCancel?() == true { return false }
        guard let publishedRevision else { return false }
        guard let liveRev = PrivateFileWriter.lstatRevision(at: url),
              liveRev == publishedRevision else {
            return false
        }
        if shouldCancel?() == true { return false }
        let bytes: Data
        if let readerOverride {
            guard let readBytes = try? readerOverride(url, { shouldCancel?() == true }) else {
                return false
            }
            bytes = readBytes
        } else {
            guard let readBytes = try? BoundedFileReader.read(
                url,
                maxBytes: FeedbackAttachmentJob.maxArchiveBytes,
                rejectSymlink: true,
                shouldCancel: shouldCancel
            ) else {
                return false
            }
            bytes = readBytes
        }
        if shouldCancel?() == true { return false }
        return FeedbackAttachmentClient.digest(bytes) == expectedDigest
    }

    /// R54 Host F-02: Runs synchronous off-main post-publication ZIP verification under a shared
    /// bounded admission ticket, cooperative cancellation token, and monotonic deadline.
    private static func verifyPublishedZIPBytesSyncBounded(
        at url: URL,
        expectedDigest: String,
        publishedRevision: BoundedFileReader.FileRevisionSnapshot?,
        timeout: TimeInterval,
        shouldCancel: (() -> Bool)? = nil,
        readerOverride: ((URL, @escaping () -> Bool) throws -> Data)? = nil
    ) -> PostPublishZIPVerifyOutcome {
        let effectiveTimeout = max(0.02, timeout)
        let pathKey = url.standardizedFileURL.path
        guard let ticket = zipVerifyAdmissionPool.tryAcquire(pathKey: pathKey) else {
            return .timedOut
        }
        let cancelToken = MaterialReadCancelFlag()
        let outcomeLock = NSLock()
        var workerOutcome: PostPublishZIPVerifyOutcome = .mismatchOrUnavailable
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                ticket.finishPhysicalWork()
                sem.signal()
            }
            let verified = Self.verifyPublishedZIPBytes(
                at: url,
                expectedDigest: expectedDigest,
                publishedRevision: publishedRevision,
                shouldCancel: { cancelToken.isCancelled || (shouldCancel?() == true) },
                readerOverride: readerOverride
            )
            outcomeLock.lock()
            workerOutcome = verified ? .verified : .mismatchOrUnavailable
            outcomeLock.unlock()
        }
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(effectiveTimeout * 1_000_000_000)
        while true {
            if shouldCancel?() == true {
                cancelToken.cancel()
                ticket.markTimedOut()
                return .timedOut
            }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs {
                cancelToken.cancel()
                ticket.markTimedOut()
                return .timedOut
            }
            let remainingNs = deadlineNs - nowNs
            let sliceNs = min(remainingNs, 50_000_000)
            if sem.wait(timeout: DispatchTime(uptimeNanoseconds: nowNs &+ sliceNs)) == .success {
                outcomeLock.lock()
                let resolved = workerOutcome
                outcomeLock.unlock()
                return resolved
            }
        }
    }

    /// R54 Host F-02: Runs detached post-release ZIP verification asynchronously with a monotonic
    /// deadline, cooperative cancellation token, bounded worker admission, and single-settlement
    /// guarantee so a hung volume always settles the verification ticket once and restores recovery UI.
    private static func verifyPublishedZIPBytesAsync(
        at url: URL,
        expectedDigest: String,
        publishedRevision: BoundedFileReader.FileRevisionSnapshot?,
        timeout: TimeInterval,
        beforeVerifyHook: ((URL) -> Void)? = nil,
        readerOverride: ((URL, @escaping () -> Bool) throws -> Data)? = nil,
        completionOnMain: @escaping (PostPublishZIPVerifyOutcome) -> Void
    ) {
        let effectiveTimeout = max(0.02, timeout)
        let pathKey = url.standardizedFileURL.path
        guard let ticket = zipVerifyAdmissionPool.tryAcquire(pathKey: pathKey) else {
            DispatchQueue.main.async {
                completionOnMain(.timedOut)
            }
            return
        }
        let cancelToken = MaterialReadCancelFlag()
        let settleLock = NSLock()
        var settled = false
        var watchdog: DispatchWorkItem?
        let settleOnceOnMain: (PostPublishZIPVerifyOutcome, Bool) -> Void = { outcome, fromTimeout in
            settleLock.lock()
            if settled {
                settleLock.unlock()
                return
            }
            settled = true
            let pendingWatchdog = watchdog
            watchdog = nil
            settleLock.unlock()
            if fromTimeout {
                cancelToken.cancel()
                ticket.markTimedOut()
            } else {
                pendingWatchdog?.cancel()
            }
            if Thread.isMainThread {
                completionOnMain(outcome)
            } else {
                DispatchQueue.main.async {
                    completionOnMain(outcome)
                }
            }
        }

        let timerWork = DispatchWorkItem {
            settleOnceOnMain(.timedOut, true)
        }
        settleLock.lock()
        watchdog = timerWork
        settleLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + effectiveTimeout, execute: timerWork)

        DispatchQueue.global(qos: .userInitiated).async {
            defer { ticket.finishPhysicalWork() }
            beforeVerifyHook?(url)
            if cancelToken.isCancelled { return }
            let verified = Self.verifyPublishedZIPBytes(
                at: url,
                expectedDigest: expectedDigest,
                publishedRevision: publishedRevision,
                shouldCancel: { cancelToken.isCancelled },
                readerOverride: readerOverride
            )
            if cancelToken.isCancelled { return }
            settleOnceOnMain(verified ? .verified : .mismatchOrUnavailable, false)
        }
    }

    /// Runs frozen package preparation and ZIP compression off the main thread, guarded by revision,
    /// selection revision, closure, destination-specific expectation tickets, and atomic pre-commit
    /// arbitration so obsolete, cancelled, or concurrently created files are never overwritten (H6-05, H10-48, H11-02, H26-02).
    func writePackageAsync(
        to url: URL,
        package: FeedbackReproduction.Package,
        expectedSelectionRevision: UInt64? = nil,
        ticket existingTicket: DestinationPublicationQueue.Ticket? = nil,
        completion: ((Result<URL, Error>) -> Void)? = nil
    ) {
        let targetSelectionRev = expectedSelectionRevision ?? resourceSelectionRevision
        guard !isChoosingDocument, !isValidatingResources, resourceSelectionRevision == targetSelectionRev else {
            if let existingTicket {
                DestinationPublicationQueue.shared.cancelTicket(existingTicket, outcome: .cancelled)
            }
            completion?(.failure(CancellationError()))
            return
        }
        // H26-02 & R46 Host F-04: Capture destination-specific expectation at confirmation and
        // invalidate any earlier in-flight ZIP verification UI callback immediately when a new
        // save attempt starts so delayed verification of an earlier ZIP can never erase a later failure.
        let pubTicket = existingTicket ?? DestinationPublicationQueue.shared.reserveTicket(for: url)
        zipOperationRevision &+= 1
        zipVerificationOperationID &+= 1
        let capturedOpRev = zipOperationRevision
        zipCommitArbiter?.tryCancelBeforeCommit()
        let arbiter = ZIPCommitArbiter()
        zipCommitArbiter = arbiter
        let compressor = compressorURL
        let customWriterWithDigest = zipWriterWithDigestForTesting
        let customWriter = zipWriterForTesting
        let detachedPresenter = detachedZIPSaveFailurePresenterForTesting
        let afterReleaseHook = afterZIPPublicationReleaseForTesting
        let beforePostReleaseVerify = beforeZIPPostReleaseVerifyHookForTesting
        let postPublishVerifyTimeout = max(0.02, zipPostPublishVerifyTimeoutForTesting ?? Self.busyOperationTimeout)
        let postPublishVerifyReader = zipPostPublishVerifyReaderForTesting
        let zipReplaceConfirm = zipReplaceConfirmationProviderForTesting
        weak let hostWindow = self.window
        let detachedRetryDestProvider = Self.detachedZIPRetryDestinationProviderForTesting
        let detachedRetryCompletion = Self.detachedZIPRetryCompletionForTesting
        updateActionAvailability()
        setStatus(.key("Preparing ZIP…"))

        func presentDetachedZIPFailure(
            _ writeError: Error,
            destination: URL,
            stage: String = "material-package"
        ) {
            let failureIncident = ErrorFeedback.capture(.general, error: writeError, stage: stage, useCachedPreferences: true)
            let retryZIPSave: () -> Void = {
                let retryURL: URL?
                if let provider = Self.detachedZIPRetryDestinationProviderForTesting ?? detachedRetryDestProvider {
                    retryURL = provider()
                } else {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "FluxMarkdown-reproduction.zip"
                    panel.allowedFileTypes = ["zip"]
                    retryURL = (panel.runModal() == .OK) ? panel.url : nil
                }
                guard let retryURL else { return }
                let retryTicket = DestinationPublicationQueue.shared.reserveTicket(for: retryURL)
                DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: retryTicket, to: retryURL) { isSuperseded, expectation, selfPubRev, done in
                    guard !isSuperseded() else {
                        done(.superseded, nil)
                        DispatchQueue.main.async { detachedRetryCompletion?(.failure(CancellationError())) }
                        return
                    }
                    let resolvedExp: DestinationExpectation
                    switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                        targetURL: retryURL,
                        expectation: expectation,
                        selfPublishedRevision: selfPubRev,
                        hostWindow: nil,
                        confirmationProvider: zipReplaceConfirm
                    ) {
                    case .success(let exp):
                        resolvedExp = exp
                    case .failure(let resolveErr):
                        if (resolveErr as? CocoaError)?.code == .userCancelled {
                            done(.cancelled, nil)
                            DispatchQueue.main.async { detachedRetryCompletion?(.failure(CancellationError())) }
                            return
                        }
                        done(.failed, nil)
                        DispatchQueue.main.async {
                            presentDetachedZIPFailure(resolveErr, destination: retryURL)
                            detachedRetryCompletion?(.failure(resolveErr))
                        }
                        return
                    }
                    guard !isSuperseded() else {
                        done(.superseded, nil)
                        DispatchQueue.main.async { detachedRetryCompletion?(.failure(CancellationError())) }
                        return
                    }
                    if resolvedExp == .captureTimedOut {
                        let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                        done(.failed, nil)
                        DispatchQueue.main.async {
                            presentDetachedZIPFailure(timeoutErr, destination: retryURL)
                            detachedRetryCompletion?(.failure(timeoutErr))
                        }
                        return
                    }
                    let retryResult: Result<BoundedFileReader.FileRevisionSnapshot?, Error> = Result {
                        // R44 Host F-01 & R46 Host F-01: Verify post-publication revision AND
                        // bounded archive SHA-256 BEFORE settling the publication ticket so
                        // detached retries and quit checks reject replaced destinations.
                        let writeOutput = try package.writeZIPWithRevision(
                            to: retryURL,
                            shouldCancel: isSuperseded,
                            compressorURL: compressor,
                            destinationExpectation: resolvedExp,
                            selfPublishedRevision: selfPubRev
                        )
                        let retryVerifyOutcome = Self.verifyPublishedZIPBytesSyncBounded(
                            at: retryURL,
                            expectedDigest: writeOutput.digest,
                            publishedRevision: writeOutput.publishedRevision,
                            timeout: postPublishVerifyTimeout,
                            shouldCancel: isSuperseded,
                            readerOverride: postPublishVerifyReader
                        )
                        switch retryVerifyOutcome {
                        case .verified:
                            return writeOutput.publishedRevision
                        case .timedOut:
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                        case .mismatchOrUnavailable:
                            throw CocoaError(.fileReadCorruptFile)
                        }
                    }
                    switch retryResult {
                    case .success(let publishedRev):
                        done(.succeeded, publishedRev)
                        DispatchQueue.main.async { (Self.detachedZIPRetryCompletionForTesting ?? detachedRetryCompletion)?(.success(retryURL)) }
                    case .failure(let retryErr):
                        done(.failed, nil)
                        DispatchQueue.main.async {
                            presentDetachedZIPFailure(retryErr, destination: retryURL)
                            (Self.detachedZIPRetryCompletionForTesting ?? detachedRetryCompletion)?(.failure(retryErr))
                        }
                    }
                }
            }
            if let pubErr = writeError as? DestinationPublicationError,
               let preservedURL = pubErr.preservedConflictFileURL {
                let isHidden = pubErr.isPreservedConflictHidden
                let recovery = IncidentNotice.makePreservedConflictRecovery(
                    preservedURL: preservedURL,
                    isHidden: isHidden,
                    defaultFilename: "Preserved-Copy.zip",
                    allowedFileTypes: ["zip"],
                    destinationProvider: FeedbackPanelStyle.isRunningUnderXCTest
                        ? { Self.preservedConflictDestinationProviderForTesting?() }
                        : Self.preservedConflictDestinationProviderForTesting,
                    revealHandler: FeedbackPanelStyle.isRunningUnderXCTest
                        ? { url in
                            if let h = Self.preservedConflictRevealHandlerForTesting {
                                h(url)
                            } else {
                                IncidentNotice.revealPreservedFileHandlerForTesting?(url)
                            }
                        }
                        : Self.preservedConflictRevealHandlerForTesting
                )
                Self.preservedConflictObserverForTesting?(preservedURL, isHidden, recovery.title, recovery.action)
                if let detachedPresenter {
                    detachedPresenter(failureIncident, destination, writeError, retryZIPSave)
                } else {
                    ErrorFeedback.present(
                        failureIncident,
                        guidance: recovery.guidance,
                        recoveryTitle: recovery.title,
                        recovery: recovery.action,
                        secondaryRecoveryTitle: "Choose Another Folder",
                        secondaryRecovery: retryZIPSave
                    )
                }
                return
            }
            if let detachedPresenter {
                detachedPresenter(failureIncident, destination, writeError, retryZIPSave)
            } else if !FeedbackPanelStyle.isRunningUnderXCTest {
                let guidance = (stage == "material-zip-verify")
                    ? "The saved ZIP file changed or is no longer available. Save a new ZIP before revealing it."
                    : "Could not save the reproduction ZIP. Choose another folder to retry saving this package."
                ErrorFeedback.present(
                    failureIncident,
                    guidance: guidance,
                    recoveryTitle: "Choose Another Folder",
                    recovery: retryZIPSave
                )
            }
        }

        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: pubTicket, to: url) { [weak self, weak hostWindow] isSuperseded, expectation, selfPubRev, releaseQueue in
            var userCancelledReplace = false
            let result: Result<(url: URL, digest: String, publishedRevision: BoundedFileReader.FileRevisionSnapshot?), Error> = Result {
                if arbiter.isCancelled {
                    throw CancellationError()
                }
                if isSuperseded() {
                    throw DestinationSupersededError()
                }
                let resolvedExp: DestinationExpectation
                if customWriterWithDigest == nil && customWriter == nil {
                    switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                        targetURL: url,
                        expectation: expectation,
                        selfPublishedRevision: selfPubRev,
                        hostWindow: hostWindow,
                        confirmationProvider: zipReplaceConfirm
                    ) {
                    case .success(let exp):
                        resolvedExp = exp
                    case .failure(let resolveErr):
                        if (resolveErr as? CocoaError)?.code == .userCancelled {
                            userCancelledReplace = true
                            throw CancellationError()
                        }
                        throw resolveErr
                    }
                    if arbiter.isCancelled {
                        throw CancellationError()
                    }
                    if isSuperseded() {
                        throw DestinationSupersededError()
                    }
                } else {
                    resolvedExp = expectation
                }
                if resolvedExp == .captureTimedOut {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                }
                let beforeCommit: () -> Bool = {
                    !isSuperseded() && arbiter.tryBeginCommit()
                }
                // Bind Show ZIP verification strictly to the exact staged archive digest returned by
                // `writeZIPWithRevision` BEFORE/AT atomic publication, and pass ONLY the writer's
                // verified post-publication revision (`nil` on mismatch) so queued saves never credit
                // another application's replacement file (H12-14, H26-02, H28-04, R44 Host F-01).
                let stagedDigest: String
                let publishedRevision: BoundedFileReader.FileRevisionSnapshot?
                if let customWriterWithDigest {
                    stagedDigest = try customWriterWithDigest(package, url, { arbiter.isCancelled || isSuperseded() }, beforeCommit)
                    publishedRevision = PrivateFileWriter.lstatRevision(at: url)
                } else if let customWriter {
                    try customWriter(package, url, { arbiter.isCancelled || isSuperseded() }, beforeCommit)
                    let writtenBytes = try BoundedFileReader.read(url, maxBytes: FeedbackAttachmentJob.maxArchiveBytes, rejectSymlink: true)
                    stagedDigest = FeedbackAttachmentClient.digest(writtenBytes)
                    publishedRevision = PrivateFileWriter.lstatRevision(at: url)
                } else {
                    let writeOutput = try package.writeZIPWithRevision(
                        to: url,
                        shouldCancel: { arbiter.isCancelled || isSuperseded() },
                        beforeCommit: beforeCommit,
                        compressorURL: compressor,
                        destinationExpectation: resolvedExp,
                        selfPublishedRevision: selfPubRev
                    )
                    stagedDigest = writeOutput.digest
                    publishedRevision = writeOutput.publishedRevision
                }
                arbiter.markCommitted()
                // R46 Host F-01 & R54 Host F-02: Verify post-publication file revision and bounded
                // SHA-256 under a monotonic deadline BEFORE settling DestinationPublicationQueue so
                // Quit never accepts a replaced/missing ZIP and hung volumes cannot block indefinitely.
                let needsPreReleaseVerify = (customWriter == nil && customWriterWithDigest == nil) || publishedRevision != nil
                if needsPreReleaseVerify {
                    let preReleaseOutcome = Self.verifyPublishedZIPBytesSyncBounded(
                        at: url,
                        expectedDigest: stagedDigest,
                        publishedRevision: publishedRevision,
                        timeout: postPublishVerifyTimeout,
                        shouldCancel: { arbiter.isCancelled || isSuperseded() },
                        readerOverride: postPublishVerifyReader
                    )
                    switch preReleaseOutcome {
                    case .verified:
                        break
                    case .timedOut:
                        throw ZIPPostPublishVerificationError(timedOut: true)
                    case .mismatchOrUnavailable:
                        throw ZIPPostPublishVerificationError(timedOut: false)
                    }
                }
                return (url, stagedDigest, publishedRevision)
            }
            let postReleaseVerifyTicket: DestinationPublicationQueue.Ticket?
            switch result {
            case .success(let saved):
                // R48 Host F-01: Reserve an application-level publication verification token BEFORE
                // releasing the destination write queue so quit-time drain waits for post-release
                // readback verification even if the materials window closes or deallocates in flight.
                let needsPostReleaseCheck = (customWriter == nil && customWriterWithDigest == nil) || saved.publishedRevision != nil
                postReleaseVerifyTicket = needsPostReleaseCheck
                    ? DestinationPublicationQueue.shared.beginExternalConfirmedWrite()
                    : nil
                releaseQueue(.succeeded, saved.publishedRevision)
                afterReleaseHook?(url)
            case .failure(is DestinationSupersededError):
                postReleaseVerifyTicket = nil
                releaseQueue(.superseded, nil)
            case .failure(is CancellationError):
                postReleaseVerifyTicket = nil
                releaseQueue(.cancelled, nil)
            case .failure:
                postReleaseVerifyTicket = nil
                releaseQueue(.failed, nil)
            }
            let runDetachedPostReleaseVerification: ((url: URL, digest: String, publishedRevision: BoundedFileReader.FileRevisionSnapshot?), DestinationPublicationQueue.Ticket, (() -> Void)?) -> Void = { saved, verifyTicket, onVerifiedOnMain in
                Self.verifyPublishedZIPBytesAsync(
                    at: saved.url,
                    expectedDigest: saved.digest,
                    publishedRevision: saved.publishedRevision,
                    timeout: postPublishVerifyTimeout,
                    beforeVerifyHook: beforePostReleaseVerify,
                    readerOverride: postPublishVerifyReader
                ) { outcome in
                    let verified = (outcome == .verified)
                    defer {
                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(
                            verifyTicket,
                            succeeded: verified
                        )
                    }
                    if verified {
                        onVerifiedOnMain?()
                        completion?(.success(saved.url))
                    } else {
                        let verifyErr: Error = (outcome == .timedOut)
                            ? NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                            : CocoaError(.fileReadCorruptFile)
                        presentDetachedZIPFailure(verifyErr, destination: saved.url, stage: "material-zip-verify")
                        completion?(.failure(verifyErr))
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self else {
                    // Window closed after destination confirmation: keep confirmed write alive and
                    // surface any real I/O or post-publish verification failure through a surviving
                    // recoverable owner (H14-13, R46 Host F-01, R48 Host F-01).
                    if case .success(let saved) = result, let verifyTicket = postReleaseVerifyTicket {
                        runDetachedPostReleaseVerification(saved, verifyTicket, nil)
                        return
                    }
                    if let verifyTicket = postReleaseVerifyTicket {
                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(verifyTicket, succeeded: false)
                    }
                    if case .failure(let writeError) = result,
                       !(writeError is CancellationError),
                       !(writeError is DestinationSupersededError) {
                        let verifyErr = writeError as? ZIPPostPublishVerificationError
                        let reportedError: Error = verifyErr?.reportedError ?? writeError
                        let stage = (verifyErr != nil) ? "material-zip-verify" : "material-package"
                        presentDetachedZIPFailure(reportedError, destination: url, stage: stage)
                        completion?(.failure(reportedError))
                        return
                    }
                    completion?(result.map(\.url))
                    return
                }
                if self.zipCommitArbiter === arbiter { self.zipCommitArbiter = nil }
                let stillCurrent = !self.isClosed
                    && !self.isChoosingDocument
                    && self.zipOperationRevision == capturedOpRev
                    && self.resourceSelectionRevision == targetSelectionRev
                if userCancelledReplace {
                    if let verifyTicket = postReleaseVerifyTicket {
                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(verifyTicket, succeeded: false)
                    }
                    if !self.isClosed && self.currentStatusKind == .key("Preparing ZIP…") {
                        self.setStatus(.none)
                    }
                    self.updateActionAvailability()
                    completion?(.failure(CancellationError()))
                    return
                }
                if !stillCurrent {
                    // If the confirmed write finished after close or selection edit, surface real
                    // failures (including post-release verification failures) through a surviving
                    // owner and report committed saves accurately (H10-48, H11-02, H14-13, R48 Host F-01).
                    switch result {
                    case .success(let saved):
                        if let verifyTicket = postReleaseVerifyTicket {
                            self.updateActionAvailability()
                            runDetachedPostReleaseVerification(saved, verifyTicket) { [weak self] in
                                guard let self, !self.isClosed, self.packageURL == nil else { return }
                                self.setStatus(.key("Previous ZIP write finished before cancellation. Save a new ZIP for your updated selection."))
                                self.updateActionAvailability()
                            }
                            return
                        }
                        if !self.isClosed && self.packageURL == nil {
                            self.setStatus(.key("Previous ZIP write finished before cancellation. Save a new ZIP for your updated selection."))
                        }
                        self.updateActionAvailability()
                        completion?(.success(saved.url))
                    case .failure(let writeError) where !(writeError is CancellationError) && !(writeError is DestinationSupersededError):
                        if let verifyTicket = postReleaseVerifyTicket {
                            DestinationPublicationQueue.shared.finishExternalConfirmedWrite(verifyTicket, succeeded: false)
                        }
                        let verifyErr = writeError as? ZIPPostPublishVerificationError
                        let reportedError: Error = verifyErr?.reportedError ?? writeError
                        let stage = (verifyErr != nil) ? "material-zip-verify" : "material-package"
                        self.updateActionAvailability()
                        presentDetachedZIPFailure(reportedError, destination: url, stage: stage)
                        completion?(.failure(reportedError))
                    default:
                        if let verifyTicket = postReleaseVerifyTicket {
                            DestinationPublicationQueue.shared.finishExternalConfirmedWrite(verifyTicket, succeeded: false)
                        }
                        self.updateActionAvailability()
                        completion?(.failure(CancellationError()))
                    }
                    return
                }
                switch result {
                case .success(let saved):
                    // H23-04, R44 Host F-10, R46 Host F-04 & R48 Host F-01: Keep this attempt in a
                    // verifying state (with `packageURL` cleared and Show ZIP disabled) until off-main
                    // readback confirms both file revision and exact staged archive SHA-256; keep
                    // the verification token active in termination drain until settled, and surface
                    // any false readback through `presentDetachedZIPFailure` even if the materials
                    // window closes, deallocates, or moves to a later operation while verifying.
                    self.zipVerificationOperationID &+= 1
                    let capturedVerifyID = self.zipVerificationOperationID
                    let capturedFailureRev = self.operationFailureRevision
                    let savedSlotText = self.activeSlot?.text ?? ""
                    let expectedRev = saved.publishedRevision
                    let expectedDigest = saved.digest
                    let savedURL = saved.url
                    guard let verifyTicket = postReleaseVerifyTicket else {
                        self.packageURL = savedURL
                        self.packageDigestSHA256 = expectedDigest
                        self.packageSelectionRevision = targetSelectionRev
                        self.clearOperationFailure()
                        self.setStatus(.key("ZIP prepared locally. Attach it on GitHub; it has not been uploaded.", tone: .success))
                        if !savedSlotText.isEmpty {
                            self.recordDurableCoverage(
                                forText: savedSlotText,
                                at: savedURL,
                                fileRevision: expectedRev,
                                archiveDigestSHA256: expectedDigest,
                                expectedPlainTextByteCount: nil,
                                requiresDiskSurvivalCheck: false
                            )
                        }
                        self.updateActionAvailability()
                        completion?(.success(savedURL))
                        return
                    }
                    self.packageURL = nil
                    self.packageDigestSHA256 = nil
                    self.packageSelectionRevision = 0
                    self.setStatus(.key("Preparing ZIP…"))
                    self.updateActionAvailability()
                    Self.verifyPublishedZIPBytesAsync(
                        at: savedURL,
                        expectedDigest: expectedDigest,
                        publishedRevision: expectedRev,
                        timeout: postPublishVerifyTimeout,
                        beforeVerifyHook: beforePostReleaseVerify,
                        readerOverride: postPublishVerifyReader
                    ) { [weak self] outcome in
                        let verified = (outcome == .verified)
                        let verifyError: Error = (outcome == .timedOut)
                            ? NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                            : CocoaError(.fileReadCorruptFile)
                        defer {
                            DestinationPublicationQueue.shared.finishExternalConfirmedWrite(
                                verifyTicket,
                                succeeded: verified
                            )
                        }
                        guard let self else {
                            if !verified {
                                presentDetachedZIPFailure(
                                    verifyError,
                                    destination: savedURL,
                                    stage: "material-zip-verify"
                                )
                            }
                            completion?(verified ? .success(savedURL) : .failure(verifyError))
                            return
                        }
                        guard !self.isClosed,
                              self.zipVerificationOperationID == capturedVerifyID,
                              self.zipOperationRevision == capturedOpRev,
                              self.operationFailureRevision == capturedFailureRev,
                              self.resourceSelectionRevision == targetSelectionRev else {
                            if !verified {
                                self.revokeDurableCoverage(forDestination: savedURL)
                                presentDetachedZIPFailure(
                                    verifyError,
                                    destination: savedURL,
                                    stage: "material-zip-verify"
                                )
                            }
                            completion?(verified ? .success(savedURL) : .failure(verifyError))
                            return
                        }
                        if verified {
                            self.packageURL = savedURL
                            self.packageDigestSHA256 = expectedDigest
                            self.packageSelectionRevision = targetSelectionRev
                            self.clearOperationFailure()
                            self.setStatus(.key("ZIP prepared locally. Attach it on GitHub; it has not been uploaded.", tone: .success))
                            if !savedSlotText.isEmpty {
                                self.recordDurableCoverage(
                                    forText: savedSlotText,
                                    at: savedURL,
                                    fileRevision: expectedRev,
                                    archiveDigestSHA256: expectedDigest,
                                    expectedPlainTextByteCount: nil,
                                    requiresDiskSurvivalCheck: true
                                )
                            }
                            self.updateActionAvailability()
                            completion?(.success(savedURL))
                        } else {
                            self.packageURL = nil
                            self.packageDigestSHA256 = nil
                            self.packageSelectionRevision = 0
                            self.revokeDurableCoverage(forDestination: savedURL)
                            self.setStatus(.key("The saved ZIP file changed or is no longer available. Save a new ZIP before revealing it.", tone: .error))
                            self.recordOperationFailure(
                                ErrorFeedback.capture(
                                    .fileRead,
                                    error: (outcome == .timedOut) ? verifyError : nil,
                                    reason: (outcome == .timedOut) ? .operationFailed : .invalidInput,
                                    stage: "material-zip-verify",
                                    useCachedPreferences: true
                                )
                            )
                            self.updateActionAvailability()
                            completion?(.failure(verifyError))
                        }
                    }
                case .failure(let verifyErr as ZIPPostPublishVerificationError):
                    self.packageURL = nil
                    self.packageDigestSHA256 = nil
                    self.packageSelectionRevision = 0
                    self.revokeDurableCoverage(forDestination: url)
                    self.setStatus(.key("The saved ZIP file changed or is no longer available. Save a new ZIP before revealing it.", tone: .error))
                    self.recordOperationFailure(
                        ErrorFeedback.capture(
                            .fileRead,
                            error: verifyErr.timedOut ? verifyErr.reportedError : nil,
                            reason: verifyErr.timedOut ? .operationFailed : .invalidInput,
                            stage: "material-zip-verify",
                            useCachedPreferences: true
                        )
                    )
                    self.updateActionAvailability()
                    completion?(.failure(verifyErr.reportedError))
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
                    self.recordOperationFailure(
                        ErrorFeedback.capture(.general, error: error, stage: "material-package", useCachedPreferences: true),
                        error: error,
                        defaultPreservedFilename: "Preserved-Copy.zip",
                        allowedFileTypes: ["zip"]
                    )
                    self.updateActionAvailability()
                    completion?(.failure(error))
                }
            }
        }
    }

    /// Resolves format and line-origin metadata strictly from `slot` (only inheriting from
    /// `draft.materialContext` for decoded legacy captured-input slots, NEVER for fallback samples
    /// or replacement documents whose URLs happen to both be nil) (H17-19).
    private func resolvedOriginMetadata(for slot: MaterialSlot) -> (
        sourceFormat: FeedbackDocumentFormat,
        windowScope: FeedbackPreviewWindowScope,
        startLineOffset: Int,
        startLineUnknown: Bool
    ) {
        let canInheritCapturedContext = (
            slot.provenance != "user-edited-fallback-sample"
                && slot.provenance != "selected-at-report-time"
                && slot.provenance != "user-edited-sample"
                && (
                    (activeModeIndex == 1 && slot.originalURL == draft.materialContext?.originalURL)
                        || (activeModeIndex == 0 && draft.materialContext?.sample != nil)
                )
        )
        let format = slot.sourceFormat
            ?? (canInheritCapturedContext ? draft.materialContext?.sourceFormat : nil)
            ?? FeedbackDocumentFormat.infer(from: slot.originalURL, displayName: slot.displayName)
        let scope = slot.windowScope
            ?? (canInheritCapturedContext ? draft.materialContext?.windowScope : nil)
            ?? .full
        let lineOffset = slot.startLineOffset
            ?? (canInheritCapturedContext ? draft.materialContext?.startLineOffset : nil)
            ?? 0
        let lineUnknown = slot.startLineUnknown
            ?? (canInheritCapturedContext ? draft.materialContext?.startLineUnknown : nil)
            ?? false
        return (format, scope, lineOffset, lineUnknown)
    }

    @objc private func saveZIP() {
        guard !isChoosingDocument, !isValidatingResources, !isSpillRestoreInFlight, !isSpillSaveInFlight, hasCompletedInitialSpillProbe else { return }
        // Merge any parent general-report redactions or diagnostics opt-out BEFORE packaging (H10-02).
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        guard let slot = activeSlot else {
            setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
            return
        }
        let modeName = (activeModeIndex == 1 && slot.provenance != "user-edited-fallback-sample") ? "document" : "sample"
        let includeDiag = draft.includeDiagnostics
        include.state = includeDiag ? .on : .off
        let diagReport = includeDiag ? draft.report : ""
        let incidentID = draft.incident.id
        let capturedSelectionRev = resourceSelectionRevision
        let maxPhysicalPrepares = max(1, Self.maxConcurrentZIPPreparesForTesting ?? Self.defaultMaxConcurrentZIPPrepares)
        let acquiredPhysicalSlot: Bool = {
            Self.zipPrepareCapLock.lock()
            defer { Self.zipPrepareCapLock.unlock() }
            guard Self.activePhysicalZIPPrepareCount < maxPhysicalPrepares else { return false }
            Self.activePhysicalZIPPrepareCount += 1
            return true
        }()
        guard acquiredPhysicalSlot else {
            zipVerificationOperationID &+= 1
            let busyErr = NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))
            setStatus(.key("Other ZIP preparations are already in progress. Wait a moment and retry.", tone: .error))
            recordOperationFailure(ErrorFeedback.capture(.fileRead, error: busyErr, reason: .operationFailed, stage: "material-package", useCachedPreferences: true))
            updateActionAvailability()
            return
        }
        zipOperationRevision &+= 1
        zipVerificationOperationID &+= 1
        let capturedOpRev = zipOperationRevision
        activePrepareZIPWatchdog?.cancel()
        activePrepareZIPWatchdog = nil
        prepareZIPArbiter?.tryCancelBeforeCommit()
        let arbiter = ZIPCommitArbiter()
        prepareZIPArbiter = arbiter
        updateActionAvailability()
        setStatus(.key("Preparing ZIP…"))
        // H34-10: Apply a bounded operation deadline BEFORE dispatching resource reads so a
        // stalled volume never leaves Save disabled indefinitely on "Preparing ZIP…".
        let prepareTimeout = max(0.05, prepareZIPTimeoutForTesting ?? Self.busyOperationTimeout)
        let prepareWatchdog = DispatchWorkItem { [weak self] in
            guard let self,
                  !self.isClosed,
                  self.prepareZIPArbiter === arbiter,
                  self.zipOperationRevision == capturedOpRev else { return }
            self.activePrepareZIPWatchdog = nil
            arbiter.tryCancelBeforeCommit()
            self.prepareZIPArbiter = nil
            // H-22: Advance `zipOperationRevision` on timeout so a late worker completion racing
            // past its final cancellation check can never open Review Package Contents or replace
            // the timeout diagnosis!
            self.zipOperationRevision &+= 1
            self.setStatus(.key("Preparing the ZIP timed out while reading selected resources. Retry, remove resources, or paste a smaller sample.", tone: .error))
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: timeoutErr, reason: .operationFailed, stage: "material-package", useCachedPreferences: true))
            self.updateActionAvailability()
        }
        activePrepareZIPWatchdog = prepareWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + prepareTimeout, execute: prepareWatchdog)
        let origin = resolvedOriginMetadata(for: slot)
        let customPreparer = zipPreparerForTesting
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                Self.zipPrepareCapLock.lock()
                Self.activePhysicalZIPPrepareCount = max(0, Self.activePhysicalZIPPrepareCount - 1)
                Self.zipPrepareCapLock.unlock()
            }
            let prepared = Result {
                if let customPreparer {
                    return try customPreparer(
                        slot.text,
                        modeName,
                        diagReport,
                        incidentID,
                        slot.originalURL,
                        slot.resources,
                        slot.provenance + "-reviewable-editable-copy",
                        origin.sourceFormat,
                        origin.windowScope,
                        origin.startLineOffset,
                        origin.startLineUnknown,
                        { arbiter.isCancelled }
                    )
                }
                return try FeedbackReproduction.prepare(
                    source: slot.text,
                    mode: modeName,
                    diagnostics: diagReport,
                    incident: incidentID,
                    originalURL: slot.originalURL,
                    resources: slot.resources,
                    provenance: slot.provenance + "-reviewable-editable-copy",
                    sourceFormat: origin.sourceFormat,
                    windowScope: origin.windowScope,
                    startLineOffset: origin.startLineOffset,
                    startLineUnknown: origin.startLineUnknown,
                    shouldCancel: { arbiter.isCancelled }
                )
            }
            DispatchQueue.main.async {
                guard let self else { return }
                let isCurrentArbiter = (self.prepareZIPArbiter === arbiter) && !arbiter.isCancelled
                if self.prepareZIPArbiter === arbiter {
                    self.activePrepareZIPWatchdog?.cancel()
                    self.activePrepareZIPWatchdog = nil
                    self.prepareZIPArbiter = nil
                }
                guard isCurrentArbiter,
                      !self.isClosed,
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
                    self.recordOperationFailure(ErrorFeedback.capture(.general, error: error, stage: "material-package", useCachedPreferences: true))
                case .success(let package):
                    // Re-sync live parent edits before review so diagnostics removed during prepare are never saved (H10-02).
                    if self.syncFromLiveParent() {
                        self.setStatus(.key("Diagnostics updated in the report window. Review and click Save Reproduction ZIP… again."))
                        return
                    }
                    let summary = package.entries.map { "\($0.name) · \(Self.formattedByteCount($0.data.count))" }.joined(separator: "\n")
                    let alert = NSAlert(); alert.messageText = ErrorFeedback.text("Review Package Contents")
                    alert.informativeText = summary + "\n\n" + ErrorFeedback.text("References not included:") + " \(package.missing.count)\n" + package.missing.joined(separator: "\n")
                    alert.addButton(withTitle: ErrorFeedback.text("Save Reproduction ZIP…")); alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
                    let reviewResp = Self.reviewPackageAlertPresenterForTesting?(alert) ?? alert.runModal()
                    guard reviewResp == .alertFirstButtonReturn,
                          !self.isClosed,
                          !self.isChoosingDocument,
                          self.zipOperationRevision == capturedOpRev,
                          self.resourceSelectionRevision == capturedSelectionRev,
                          !self.syncFromLiveParent() else {
                        self.setStatus(.none)
                        return
                    }
                    let chosenURL: URL?
                    if let destProvider = self.saveZIPDestinationProviderForTesting {
                        chosenURL = destProvider()
                    } else {
                        let panel = NSSavePanel(); panel.nameFieldStringValue = "FluxMarkdown-reproduction.zip"; panel.allowedFileTypes = ["zip"]
                        chosenURL = (panel.runModal() == .OK) ? panel.url : nil
                    }
                    guard let url = chosenURL,
                          !self.isClosed,
                          !self.isChoosingDocument,
                          self.zipOperationRevision == capturedOpRev,
                          self.resourceSelectionRevision == capturedSelectionRev,
                          !self.syncFromLiveParent() else {
                        self.setStatus(.none)
                        return
                    }
                    let pubTicket = DestinationPublicationQueue.shared.reserveTicket(for: url)
                    self.writePackageAsync(to: url, package: package, expectedSelectionRevision: capturedSelectionRev, ticket: pubTicket)
                }
            }
        }
    }

    private var isVerifyingZIPForReveal = false
    private var activeShowZIPOperationID: UInt64 = 0
    internal var showZIPVerifyTimeoutForTesting: TimeInterval? = nil
    internal var showZIPReaderForTesting: ((URL, @escaping () -> Bool) throws -> Data)? = nil

    internal var isVerifyingZIPForRevealForTesting: Bool { isVerifyingZIPForReveal }
    internal func configureSavedPackageForTesting(url: URL, digest: String) {
        packageURL = url
        packageDigestSHA256 = digest
        packageSelectionRevision = resourceSelectionRevision
        updateActionAvailability()
    }
    internal func triggerShowZIPForTesting() {
        showZIP()
    }

    @objc private func showZIP() {
        guard !isChoosingDocument,
              !isValidatingResources,
              !isVerifyingZIPForReveal,
              let url = packageURL,
              let expectedDigest = packageDigestSHA256,
              packageSelectionRevision == resourceSelectionRevision else {
            if !isVerifyingZIPForReveal {
                setStatus(.key("Save a ZIP first, then attach it from Finder."))
            }
            return
        }
        let capturedSelectionRev = resourceSelectionRevision
        let revealer = fileRevealerForTesting ?? { target in
            NSWorkspace.shared.activateFileViewerSelecting([target])
        }
        activeShowZIPOperationID &+= 1
        let opID = activeShowZIPOperationID
        isVerifyingZIPForReveal = true
        updateActionAvailability()
        let verifyTimeout = max(0.02, showZIPVerifyTimeoutForTesting ?? 8.0)
        let customReader = showZIPReaderForTesting
        let pathKey = url.standardizedFileURL.path
        // R59 H-F10: Coalesce Show ZIP reveals per package with a monotonic operation ID, bounded
        // read deadline, and shared physical concurrency admission so reversed completions can
        // never undo a successful reveal and stalled volumes cannot accumulate physical reads.
        guard let ticket = Self.zipVerifyAdmissionPool.tryAcquire(pathKey: pathKey) else {
            isVerifyingZIPForReveal = false
            updateActionAvailability()
            setStatus(.key("Could not read the saved ZIP file. Check permissions or save a new ZIP before revealing it.", tone: .error))
            recordOperationFailure(ErrorFeedback.capture(.fileRead, error: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)), reason: .operationFailed, stage: "material-zip-verify", useCachedPreferences: true))
            return
        }
        let cancelToken = MaterialReadCancelFlag()
        let settleLock = NSLock()
        var settled = false
        var watchdog: DispatchWorkItem?
        let finishOnceOnMain: (ZIPVerificationOutcome, Bool) -> Void = { [weak self] outcome, fromTimeout in
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let pendingTimer = watchdog
            watchdog = nil
            settleLock.unlock()
            if fromTimeout {
                cancelToken.cancel()
                ticket.markTimedOut()
            } else {
                pendingTimer?.cancel()
            }
            let deliver = {
                guard let self else { return }
                guard self.activeShowZIPOperationID == opID else { return }
                self.isVerifyingZIPForReveal = false
                guard !self.isClosed,
                      self.packageURL == url,
                      self.packageDigestSHA256 == expectedDigest,
                      self.resourceSelectionRevision == capturedSelectionRev else {
                    self.updateActionAvailability()
                    return
                }
                switch outcome {
                case .valid:
                    self.updateActionAvailability()
                    revealer(url)
                case .changed:
                    self.packageURL = nil
                    self.packageDigestSHA256 = nil
                    self.packageSelectionRevision = 0
                    self.revokeDurableCoverage(forDestination: url)
                    self.setStatus(.key("The saved ZIP file changed or is no longer available. Save a new ZIP before revealing it.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, reason: .invalidInput, stage: "material-zip-verify", useCachedPreferences: true))
                    self.updateActionAvailability()
                case .readFailed(let error):
                    self.packageURL = nil
                    self.packageDigestSHA256 = nil
                    self.packageSelectionRevision = 0
                    self.revokeDurableCoverage(forDestination: url)
                    self.setStatus(.key("Could not read the saved ZIP file. Check permissions or save a new ZIP before revealing it.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: error, stage: "material-zip-verify", useCachedPreferences: true))
                    self.updateActionAvailability()
                }
            }
            if Thread.isMainThread { deliver() } else { DispatchQueue.main.async(execute: deliver) }
        }
        let timer = DispatchWorkItem {
            finishOnceOnMain(.readFailed(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))), true)
        }
        settleLock.lock()
        watchdog = timer
        settleLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + verifyTimeout, execute: timer)

        DispatchQueue.global(qos: .userInitiated).async {
            defer { ticket.finishPhysicalWork() }
            let outcome: ZIPVerificationOutcome = {
                do {
                    let data: Data
                    if let customReader {
                        data = try customReader(url) { cancelToken.isCancelled }
                    } else {
                        data = try BoundedFileReader.read(url, maxBytes: FeedbackAttachmentJob.maxArchiveBytes, rejectSymlink: true, shouldCancel: { cancelToken.isCancelled })
                    }
                    if cancelToken.isCancelled {
                        return .readFailed(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
                    }
                    return FeedbackAttachmentClient.digest(data) == expectedDigest ? .valid : .changed
                } catch {
                    return .readFailed(error)
                }
            }()
            finishOnceOnMain(outcome, false)
        }
    }

    @objc func openPage() {
        guard !isChoosingDocument, !isValidatingResources, !isSpillSaveInFlight else { return }
        // Merge any parent general-report redactions, resets, or diagnostics opt-out BEFORE handing off (H10-02, H11-01).
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        guard let slot = activeSlot else {
            setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
            return
        }
        let modeName = (activeModeIndex == 1 && slot.provenance != "user-edited-fallback-sample") ? "document" : "sample"
        let includeDiag = draft.includeDiagnostics
        include.state = includeDiag ? .on : .off
        handoffRevision &+= 1
        // Build an explicit immutable revisioned handoff snapshot instead of mutating a shared
        // draft in place behind an already-open IncidentReportWindow.
        let handoff = IncidentDraft(draft.incident)
        // F-09: Apply diagnostics inclusion BEFORE transferring notes via `adoptTransferredNotes`
        // so untouched auto-generated default summaries reflect the editor's privacy opt-out!
        handoff.includeDiagnostics = includeDiag
        handoff.adoptTransferredNotes(
            draft.notes,
            isAutoGeneratedDefault: draft.isUsingAutoGeneratedDefaultNotes,
            preserveExactText: true
        )
        handoff.textEditRevision = draft.textEditRevision
        handoff.diagnosticsEditRevision = draft.diagnosticsEditRevision
        handoff.diagnosticsContentRevision = draft.diagnosticsContentRevision
        handoff.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice
        handoff.userEditedDiagnostics = draft.userEditedDiagnostics
        handoff.customDiagnostics = draft.customDiagnostics
        handoff.includeDocument = true
        handoff.attachmentResources = slot.resources
        handoff.restoredUpload = false
        handoff.shareAttachment = false
        handoff.materialRevision = handoffRevision
        handoff.explicitMaterialSelection = true
        let origin = resolvedOriginMetadata(for: slot)
        handoff.materialContext = FeedbackMaterialContext(
            document: slot.text,
            sample: modeName == "sample" ? slot.text : sampleSlot.text,
            originalURL: slot.originalURL,
            provenance: slot.provenance,
            displayName: slot.displayName ?? ((modeName == "sample" ? "sample." : "document.") + origin.sourceFormat.fileExtension),
            startLineOffset: origin.startLineOffset,
            mode: modeName,
            sourceFormat: origin.sourceFormat,
            windowScope: origin.windowScope,
            startLineUnknown: origin.startLineUnknown
        )
        reportHandler(handoff)
    }

    /// Enumerates EVERY non-empty draft slot with structured re-localizable descriptors (H15-14, H17-18, H18-22).
    private func populatedPlainTextCandidatesWithDescriptors() -> [(descriptor: PlainTextSlotDescriptor, label: String, defaultFilename: String, text: String)] {
        commitCurrentEditorText()
        var raw: [(descriptor: PlainTextSlotDescriptor, defaultFilename: String, text: String)] = []
        if let active = activeSlot, !active.text.isEmpty {
            let name = active.displayName ?? (activeModeIndex == 1 ? "document.md" : "sample.md")
            raw.append((descriptor: PlainTextSlotDescriptor(kind: .active, filename: name), defaultFilename: name, text: active.text))
        }
        if activeModeIndex != 0, !sampleSlot.text.isEmpty {
            let name = sampleSlot.displayName ?? "sample.md"
            raw.append((descriptor: PlainTextSlotDescriptor(kind: .inactiveSample, filename: name), defaultFilename: name, text: sampleSlot.text))
        }
        if activeModeIndex != 1, let doc = documentSlot, !doc.text.isEmpty {
            let name = doc.displayName ?? "document.md"
            raw.append((descriptor: PlainTextSlotDescriptor(kind: .inactiveDocument, filename: name), defaultFilename: name, text: doc.text))
        }
        if let prev = previousDocumentSlot, !prev.text.isEmpty {
            let name = prev.displayName ?? "previous-document.md"
            raw.append((descriptor: PlainTextSlotDescriptor(kind: .previousDocument, filename: name), defaultFilename: name, text: prev.text))
        }
        for (idx, alt) in retainedAlternates.enumerated() {
            if !alt.sampleSlot.text.isEmpty {
                let name = alt.sampleSlot.displayName ?? "saved-sample.md"
                raw.append((descriptor: PlainTextSlotDescriptor(kind: .alternate(index: idx, totalCount: retainedAlternates.count, roleKey: "Failed fragment"), filename: name), defaultFilename: name, text: alt.sampleSlot.text))
            }
            if let altDoc = alt.documentSlot, !altDoc.text.isEmpty {
                let name = altDoc.displayName ?? "saved-document.md"
                raw.append((descriptor: PlainTextSlotDescriptor(kind: .alternate(index: idx, totalCount: retainedAlternates.count, roleKey: "Complete document"), filename: name), defaultFilename: name, text: altDoc.text))
            }
            if let altPrev = alt.previousDocumentSlot, !altPrev.text.isEmpty {
                let name = altPrev.displayName ?? "saved-previous-document.md"
                raw.append((descriptor: PlainTextSlotDescriptor(kind: .alternate(index: idx, totalCount: retainedAlternates.count, roleKey: "Restore Previous Document"), filename: name), defaultFilename: name, text: altPrev.text))
            }
        }
        // Guarantee every label is unique so NSPopUpButton never deduplicates identically titled items (H17-18).
        var counts: [String: Int] = [:]
        for item in raw { counts[item.descriptor.localizedLabel(), default: 0] += 1 }
        var seen: [String: Int] = [:]
        return raw.map { item in
            let baseLabel = item.descriptor.localizedLabel()
            var desc = item.descriptor
            if (counts[baseLabel] ?? 0) > 1 {
                let n = (seen[baseLabel] ?? 0) + 1
                seen[baseLabel] = n
                desc.disambiguationIndex = n
            }
            return (descriptor: desc, label: desc.localizedLabel(), defaultFilename: item.defaultFilename, text: item.text)
        }
    }

    /// Enumerates EVERY non-empty draft slot (including each alternate's `previousDocumentSlot`)
    /// with unique disambiguated labels so Save Plain Text never hides versions (H15-14, H17-18).
    func populatedPlainTextCandidates() -> [(label: String, defaultFilename: String, text: String)] {
        populatedPlainTextCandidatesWithDescriptors().map { ($0.label, $0.defaultFilename, $0.text) }
    }

    /// Builds a scrollable chooser alert over ALL populated draft candidates (H17-18).
    static func buildPlainTextChooserAlert(
        for candidates: [(label: String, defaultFilename: String, text: String)]
    ) -> (alert: NSAlert, popup: NSPopUpButton) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = ErrorFeedback.text("Choose Draft to Save as Plain Text")
        alert.informativeText = ErrorFeedback.text("The active editor is empty, but other draft slots contain edits. Choose which draft to save.")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26), pullsDown: false)
        for item in candidates {
            popup.menu?.addItem(NSMenuItem(title: item.label, action: nil, keyEquivalent: ""))
        }
        if !candidates.isEmpty {
            popup.selectItem(at: 0)
        }
        alert.accessoryView = popup
        alert.addButton(withTitle: ErrorFeedback.text("Save Plain Text…"))
        alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
        return (alert, popup)
    }

    /// Saves the selected draft text directly as plain UTF-8 Markdown independent of the 20 MiB
    /// upload ZIP budget. When the active slot is empty, explicitly offers ALL populated inactive
    /// and alternate slot(s) via a scrollable picker and binds success text to the exact slot and revision (H13-12, H15-14, H17-18).
    private func savePlainTextDraft(completion: ((Bool) -> Void)? = nil) {
        commitCurrentEditorText()
        let activeText = activeSlot?.text ?? ""
        let chosenCandidate: (descriptor: PlainTextSlotDescriptor, label: String, defaultFilename: String, text: String)
        if !activeText.isEmpty {
            let name = activeSlot?.displayName ?? "FluxMarkdown-draft.md"
            let desc = PlainTextSlotDescriptor(kind: .active, filename: name)
            chosenCandidate = (descriptor: desc, label: desc.localizedLabel(), defaultFilename: name, text: activeText)
        } else {
            let populated = populatedPlainTextCandidatesWithDescriptors()
            let plainList = populated.map { ($0.label, $0.defaultFilename, $0.text) }
            guard !populated.isEmpty else {
                setStatus(.key("There is no draft text to save.", tone: .warning))
                completion?(false)
                return
            }
            if populated.count == 1 {
                chosenCandidate = populated[0]
            } else if let chooser = Self.choosePlainTextSlotForTesting {
                guard let idx = chooser(plainList), populated.indices.contains(idx) else {
                    completion?(false)
                    return
                }
                chosenCandidate = populated[idx]
            } else if let presenter = Self.presentPlainTextChooserAlertForTesting {
                let (alert, popup) = Self.buildPlainTextChooserAlert(for: plainList)
                let resp = presenter(alert, popup)
                let idx = popup.indexOfSelectedItem
                guard resp == .alertFirstButtonReturn, populated.indices.contains(idx) else {
                    completion?(false)
                    return
                }
                chosenCandidate = populated[idx]
            } else if FeedbackPanelStyle.isRunningUnderXCTest {
                // Default to the largest populated draft in headless tests when no chooser hook is set.
                chosenCandidate = populated.max(by: { $0.text.utf8.count < $1.text.utf8.count }) ?? populated[0]
            } else {
                let (alert, popup) = Self.buildPlainTextChooserAlert(for: plainList)
                let resp = alert.runModal()
                let idx = popup.indexOfSelectedItem
                guard resp == .alertFirstButtonReturn, populated.indices.contains(idx) else {
                    completion?(false)
                    return
                }
                chosenCandidate = populated[idx]
            }
        }
        let text = chosenCandidate.text
        let savedSlotDescriptor = chosenCandidate.descriptor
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
        let usedDefaultWriter = (plainTextFileWriterForTesting == nil)
        let expectedData = Data(text.utf8)
        let expectedByteCount = expectedData.count
        let customWriter = plainTextFileWriterForTesting
        let beforeWriteHook = beforePlainTextWriteHookForTesting
        let capturedIncidentIDForPlain = draft.incident.id
        let plainTextReplaceConfirm = plainTextReplaceConfirmationProviderForTesting
        weak let hostWindow = self.window
        // H25-04, Q27-01 & H28-04: Capture destination expectation immediately at confirmation so
        // a file created or modified by another writer while the queue is busy is never overwritten
        // without asking, while recognizing an unchanged file previously written by this same window!
        let knownOwnRevision = durablySavedByDestination[url.standardizedFileURL.path]?.fileRevision
        let ticket = DestinationPublicationQueue.shared.reserveTicket(for: url, confirmedExistingRevision: knownOwnRevision)
        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: url) { [weak self, weak hostWindow] isSuperseded, expectation, selfPubRev, done in
            beforeWriteHook?(url)
            guard !isSuperseded() else {
                done(.superseded, nil)
                DispatchQueue.main.async { completion?(false) }
                return
            }
            var effectiveExpectation = expectation
            var resolveErr: Error? = nil
            if let selfPubRev {
                effectiveExpectation = .replaceExisting(selfPubRev)
            } else if customWriter == nil {
                switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                    targetURL: url,
                    expectation: expectation,
                    selfPublishedRevision: selfPubRev,
                    hostWindow: hostWindow,
                    confirmationProvider: plainTextReplaceConfirm
                ) {
                case .success(let exp):
                    effectiveExpectation = exp
                case .failure(let err):
                    if (err as? CocoaError)?.code == .userCancelled {
                        done(.cancelled, nil)
                        DispatchQueue.main.async { completion?(false) }
                        return
                    }
                    resolveErr = err
                }
                if resolveErr == nil && isSuperseded() {
                    done(.superseded, nil)
                    DispatchQueue.main.async { completion?(false) }
                    return
                }
            }
            let writeResult: Result<BoundedFileReader.FileRevisionSnapshot?, Error>
            if let resolveErr {
                writeResult = .failure(resolveErr)
            } else if effectiveExpectation == .captureTimedOut {
                writeResult = .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            } else if let customWriter {
                writeResult = Result {
                    try customWriter(text, url)
                    return PrivateFileWriter.lstatRevision(at: url)
                }
            } else {
                // H24-05, H25-04 & R45 Host F-06: Bind saved bytes directly to the committed file
                // identity and require bounded exact-byte verification if publication revision is nil.
                writeResult = Result {
                    let rawRev = try PrivateFileWriter.writeAtomicWithExpectation(
                        expectedData,
                        to: url,
                        expectation: effectiveExpectation
                    )
                    guard let verifiedRev = PrivateFileWriter.verifyPublishedBytesAndRevision(
                        at: url,
                        expectedData: expectedData,
                        returnedRevision: rawRev
                    ) else {
                        throw DestinationPublicationError.destinationChanged
                    }
                    return verifiedRev
                }
            }
            let savedFileRevision: BoundedFileReader.FileRevisionSnapshot?
            switch writeResult {
            case .success(let rev):
                savedFileRevision = rev
                done(.succeeded, rev)
            case .failure:
                savedFileRevision = nil
                done(.failed, nil)
            }
            DispatchQueue.main.async {
                guard let self else {
                    if case .failure(let error) = writeResult {
                        _ = Self.recordPreservedConflict(
                            for: capturedIncidentIDForPlain,
                            error: error,
                            defaultPreservedFilename: "Preserved-Copy.md",
                            allowedFileTypes: ["md"],
                            hostWindow: nil,
                            presentDetached: true,
                            stage: "material-plain-save"
                        )
                    }
                    completion?(false)
                    return
                }
                let isLatestAttempt = !self.isClosed && self.plainTextSaveAttemptID == capturedSaveAttempt
                switch writeResult {
                case .success:
                    // Preserve any newer failure (e.g. failed document choice) and bind success text
                    // to the exact slot, destination, revision, and expected byte count saved (H14-15, H15-14, H22-01, H24-05).
                    if isLatestAttempt && self.operationFailureRevision == capturedErrorRev {
                        if self.resourceSelectionRevision == capturedSelectionRev {
                            self.recordDurableCoverage(
                                forText: text,
                                at: url,
                                fileRevision: savedFileRevision,
                                archiveDigestSHA256: nil,
                                expectedPlainTextByteCount: expectedByteCount,
                                requiresDiskSurvivalCheck: usedDefaultWriter || savedFileRevision != nil
                            )
                            self.clearOperationFailure()
                            self.setStatus(.savedPlainText(savedSlotDescriptor, tone: .success))
                        } else {
                            self.setStatus(.key("Saved previous draft snapshot locally. Current edits are not in that file."))
                        }
                    }
                    completion?(true)
                case .failure(let error):
                    if isLatestAttempt {
                        self.setStatus(.key("Could not save the draft text. Choose another save location or keep this window open.", tone: .error))
                        self.recordOperationFailure(
                            ErrorFeedback.capture(.fileSave, error: error, stage: "material-plain-save", useCachedPreferences: true),
                            error: error,
                            defaultPreservedFilename: "Preserved-Copy.md",
                            allowedFileTypes: ["md"]
                        )
                    } else {
                        // R44 Host F-06: Even when a late plain-text rescue fails after close or a
                        // newer attempt, retain and surface any hidden displaced file for recovery.
                        _ = Self.recordPreservedConflict(
                            for: capturedIncidentIDForPlain,
                            error: error,
                            defaultPreservedFilename: "Preserved-Copy.md",
                            allowedFileTypes: ["md"],
                            hostWindow: self.isClosed ? nil : self.window,
                            presentDetached: self.isClosed,
                            stage: "material-plain-save"
                        )
                    }
                    completion?(false)
                }
            }
        }
    }

    private func probeCanOfferZIPOffMain(
        completion: @escaping (ZIPBudgetProbeOutcome) -> Void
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
                if first {
                    completion(.indeterminate(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                }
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
                    if first { completion(fits ? .fits : .exceedsLimit) }
                }
            }
            return
        }
        guard let slot = activeSlot, !slot.text.isEmpty else {
            completion(.emptyActiveSelection)
            return
        }
        let modeName = (activeModeIndex == 1 && slot.provenance != "user-edited-fallback-sample") ? "document" : "sample"
        let includeDiag = draft.includeDiagnostics
        let diagReport = includeDiag ? draft.report : ""
        let limit = Self.zipInputLimitForTesting ?? FeedbackReproduction.inputLimit
        // Fast pure-memory rejection before touching any external resource volume!
        if slot.text.utf8.count + diagReport.utf8.count >= limit {
            completion(.exceedsLimit)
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
            // Report timeout as `.indeterminate` instead of misdiagnosing it as a 20 MB limit (H15-16, H16-17).
            if first {
                completion(.indeterminate(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.02, timeout), execute: timer)
        let origin = resolvedOriginMetadata(for: slot)
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = FeedbackReproduction.fitsWithinPackageBudgetDetailed(
                source: slot.text,
                mode: modeName,
                diagnostics: diagReport,
                incident: incidentID,
                originalURL: slot.originalURL,
                resources: slot.resources,
                provenance: slot.provenance + "-reviewable-editable-copy",
                sourceFormat: origin.sourceFormat,
                windowScope: origin.windowScope,
                startLineOffset: origin.startLineOffset,
                startLineUnknown: origin.startLineUnknown,
                limit: limit
            )
            DispatchQueue.main.async {
                timer.cancel()
                lock.lock()
                let first = !settled
                settled = true
                lock.unlock()
                if first {
                    switch outcome {
                    case .fits: completion(.fits)
                    case .exceedsLimit: completion(.exceedsLimit)
                    case .indeterminate: completion(.indeterminate(nil))
                    }
                }
            }
        }
    }

    /// H-06: Saves a notes-only report directly using the latest notes and current diagnostics
    /// consent when close-time spill storage fails and no populated sample/document slots exist.
    private func saveReportDraft(completion: ((Bool) -> Void)? = nil) {
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        let reportText = draft.finalReportText
        guard !reportText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            setStatus(.key("There is no report content to save.", tone: .warning))
            completion?(false)
            return
        }
        let defaultName = "FluxMarkdown-report.md"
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
        let capturedIncidentIDForReport = draft.incident.id
        let capturedEditFingerprint = currentPersistedEditFingerprint()
        let capturedErrorRev = operationFailureRevision
        let expectedData = Data(reportText.utf8)
        let customWriter = plainTextFileWriterForTesting
        let beforeWriteHook = beforePlainTextWriteHookForTesting
        let replaceConfirm = plainTextReplaceConfirmationProviderForTesting
        weak let hostWindow = self.window
        let knownOwnRevision = durablySavedByDestination[url.standardizedFileURL.path]?.fileRevision
        let ticket = DestinationPublicationQueue.shared.reserveTicket(for: url, confirmedExistingRevision: knownOwnRevision)
        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: url) { [weak self, weak hostWindow] isSuperseded, expectation, selfPubRev, done in
            beforeWriteHook?(url)
            guard !isSuperseded() else {
                done(.superseded, nil)
                DispatchQueue.main.async { completion?(false) }
                return
            }
            var effectiveExpectation = expectation
            var resolveErr: Error? = nil
            if let selfPubRev {
                effectiveExpectation = .replaceExisting(selfPubRev)
            } else if customWriter == nil {
                switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                    targetURL: url,
                    expectation: expectation,
                    selfPublishedRevision: selfPubRev,
                    hostWindow: hostWindow,
                    confirmationProvider: replaceConfirm
                ) {
                case .success(let exp):
                    effectiveExpectation = exp
                case .failure(let err):
                    if (err as? CocoaError)?.code == .userCancelled {
                        done(.cancelled, nil)
                        DispatchQueue.main.async { completion?(false) }
                        return
                    }
                    resolveErr = err
                }
                if resolveErr == nil && isSuperseded() {
                    done(.superseded, nil)
                    DispatchQueue.main.async { completion?(false) }
                    return
                }
            }
            let writeResult: Result<BoundedFileReader.FileRevisionSnapshot?, Error>
            if let resolveErr {
                writeResult = .failure(resolveErr)
            } else if effectiveExpectation == .captureTimedOut {
                writeResult = .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            } else if let customWriter {
                writeResult = Result {
                    try customWriter(reportText, url)
                    return PrivateFileWriter.lstatRevision(at: url)
                }
            } else {
                // R45 Host F-06: Require verified publication revision or bounded exact-byte
                // readback before treating manual Save Report… as successful.
                writeResult = Result {
                    let rawRev = try PrivateFileWriter.writeAtomicWithExpectation(
                        expectedData,
                        to: url,
                        expectation: effectiveExpectation
                    )
                    guard let verifiedRev = PrivateFileWriter.verifyPublishedBytesAndRevision(
                        at: url,
                        expectedData: expectedData,
                        returnedRevision: rawRev
                    ) else {
                        throw DestinationPublicationError.destinationChanged
                    }
                    return verifiedRev
                }
            }
            switch writeResult {
            case .success(let rev):
                done(.succeeded, rev)
            case .failure:
                done(.failed, nil)
            }
            DispatchQueue.main.async {
                guard let self else {
                    if case .failure(let error) = writeResult {
                        _ = Self.recordPreservedConflict(
                            for: capturedIncidentIDForReport,
                            error: error,
                            defaultPreservedFilename: "Preserved-Report.md",
                            allowedFileTypes: ["md"],
                            hostWindow: nil,
                            presentDetached: true,
                            stage: "material-plain-save"
                        )
                    }
                    completion?(false)
                    return
                }
                let isLatestAttempt = !self.isClosed && self.plainTextSaveAttemptID == capturedSaveAttempt
                switch writeResult {
                case .success:
                    if isLatestAttempt && self.operationFailureRevision == capturedErrorRev {
                        // R40 F-08: Pull latest live parent edits and compare the FULL edit
                        // fingerprint (notes + diagnostics + selection) before certifying success!
                        _ = self.syncFromLiveParent()
                        if self.currentPersistedEditFingerprint() == capturedEditFingerprint {
                            self.clearOperationFailure()
                            self.setStatus(.key("Saved report copy locally.", tone: .success))
                        } else {
                            self.setStatus(.key("Saved previous draft snapshot locally. Current edits are not in that file."))
                        }
                    }
                    completion?(true)
                case .failure(let error):
                    if isLatestAttempt {
                        self.setStatus(.key("Could not save the report copy. Choose another save location or keep this window open.", tone: .error))
                        self.recordOperationFailure(
                            ErrorFeedback.capture(.fileSave, error: error, stage: "material-plain-save", useCachedPreferences: true),
                            error: error,
                            defaultPreservedFilename: "Preserved-Report.md",
                            allowedFileTypes: ["md"]
                        )
                    } else {
                        // R44 Host F-06: Preserve displaced files from late report-copy failures too.
                        _ = Self.recordPreservedConflict(
                            for: capturedIncidentIDForReport,
                            error: error,
                            defaultPreservedFilename: "Preserved-Report.md",
                            allowedFileTypes: ["md"],
                            hostWindow: self.isClosed ? nil : self.window,
                            presentDetached: self.isClosed,
                            stage: "material-plain-save"
                        )
                    }
                    completion?(false)
                }
            }
        }
    }

    private func presentOversizedCloseRecovery(
        spillOutcome: SpillWriteOutcome,
        budgetOutcome: ZIPBudgetProbeOutcome,
        capturedFingerprint: PersistedEditFingerprint
    ) {
        guard !isClosed, currentPersistedEditFingerprint() == capturedFingerprint else { return }
        let offerZIP: Bool = { if case .fits = budgetOutcome { return true }; return false }()
        let confirmedExceedsLimit: Bool = { if case .exceedsLimit = budgetOutcome { return true }; return false }()
        let hasPopulatedText = !populatedPlainTextCandidates().isEmpty
        // H-06: Only offer the slot plain-text exporter when at least one sample/document slot
        // contains text. For notes-only drafts, offer saving the report with current diagnostics
        // consent so the offered action preserves the user's latest notes instead of failing.
        let offerPlainText = hasPopulatedText
        let hasReportContent = !draft.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.userEditedDiagnostics
        let offerSaveReport = !offerZIP && !offerPlainText && hasReportContent

        // Capture the actual spill/probe failure BEFORE opening the dialog and attach shared
        // contextual feedback controls so disk errors & timeouts are reportable directly (H16-17).
        let capturedError: Error? = {
            switch spillOutcome {
            case .ioFailed(let err): return err
            case .quotaExceeded, .entryTooLarge: return CocoaError(.fileWriteOutOfSpace)
            case .succeeded, .superseded: return nil
            }
        }() ?? {
            if case .indeterminate(let err) = budgetOutcome { return err }
            return nil
        }()
        let incident = ErrorFeedback.capture(.fileSave, error: capturedError, stage: "material-spill-save", useCachedPreferences: true)
        let incidentDraft = IncidentDraft(incident)
        incidentDraft.includeDocument = false
        incidentDraft.materialContext = nil

        Self.lastOversizedCloseOfferedZIPForTesting = offerZIP
        Self.lastOversizedCloseOfferedPlainTextForTesting = offerPlainText
        Self.lastOversizedCloseOfferedSaveReportForTesting = offerSaveReport
        Self.lastOversizedCloseDiagnosedSizeLimitForTesting = confirmedExceedsLimit
        Self.lastOversizedCloseIncidentForTesting = incident

        let choice: OversizedCloseChoice
        if let hook = Self.confirmOversizedCloseAlertForTesting {
            choice = hook(self)
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.accessoryView = IncidentFeedbackControls(draft: incidentDraft)
            if case .ioFailed = spillOutcome {
                alert.messageText = ErrorFeedback.text("Reproduction materials could not be saved automatically")
                alert.informativeText = offerSaveReport
                    ? ErrorFeedback.text("Automatic local storage failed. Save a report copy, keep this window open, or discard these edits.")
                    : ErrorFeedback.text("Automatic local storage failed. Save a manual copy, keep this window open, or discard these edits.")
            } else if confirmedExceedsLimit {
                alert.messageText = ErrorFeedback.text("Reproduction materials are too large to archive automatically")
                alert.informativeText = ErrorFeedback.text("This selection exceeds the 20 MB ZIP limit. Save the active draft as plain text, keep this window open, or discard edits.")
            } else if offerZIP {
                alert.messageText = ErrorFeedback.text("Reproduction materials are too large to archive automatically")
                alert.informativeText = ErrorFeedback.text("Save a Reproduction ZIP or plain text first, keep this window open, or close and discard these oversized edits.")
            } else if offerSaveReport {
                alert.messageText = ErrorFeedback.text("Reproduction materials could not be archived automatically")
                alert.informativeText = ErrorFeedback.text("Automatic local storage failed. Save a report copy, keep this window open, or discard these edits.")
            } else {
                // Indeterminate probe (timeout / resource error) or empty active slot: NEVER claim 20 MB size limit (H16-17)!
                alert.messageText = ErrorFeedback.text("Reproduction materials could not be archived automatically")
                alert.informativeText = ErrorFeedback.text("Automatic archiving could not be verified. Save your draft as plain text, keep this window open, or discard edits.")
            }
            // Include a direct "Report This Problem" action in ALL alert layouts wired to the exact
            // same configured `incidentDraft` shown in `IncidentFeedbackControls` (H17-34, H-06).
            var actionChoices: [OversizedCloseChoice] = [.keepOpen]
            alert.addButton(withTitle: ErrorFeedback.text("Keep Open"))
            if offerZIP {
                alert.addButton(withTitle: ErrorFeedback.text("Save Reproduction ZIP…"))
                actionChoices.append(.saveZIP)
            }
            if offerPlainText {
                alert.addButton(withTitle: ErrorFeedback.text("Save Plain Text…"))
                actionChoices.append(.savePlainText)
            } else if offerSaveReport {
                alert.addButton(withTitle: ErrorFeedback.text("Save Report…"))
                actionChoices.append(.saveReport)
            }
            alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
            actionChoices.append(.reportProblem)
            alert.addButton(withTitle: ErrorFeedback.text("Discard Edits"))
            actionChoices.append(.discardAndClose)
            let resp = Self.oversizedCloseAlertPresenterForTesting?(alert, incidentDraft) ?? alert.runModal()
            let idx = resp.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            if actionChoices.indices.contains(idx) {
                choice = actionChoices[idx]
            } else {
                choice = .keepOpen
            }
        }
        // H19-09: Keep `unresolvedFailedSpillByIncident` set across Keep Open, Report Problem,
        // and cancelled/failed Save ZIP / Save Plain Text / Save Report attempts; clear it ONLY
        // on explicit Discard Edits or once a verified save covers the latest dirty revision!
        switch choice {
        case .keepOpen:
            pendingCloseDisposition = .none
        case .saveZIP:
            pendingCloseDisposition = .none
            DispatchQueue.main.async { [weak self] in self?.saveZIP() }
        case .savePlainText:
            pendingCloseDisposition = .none
            DispatchQueue.main.async { [weak self] in self?.savePlainTextDraft() }
        case .saveReport:
            pendingCloseDisposition = .none
            DispatchQueue.main.async { [weak self] in self?.saveReportDraft() }
        case .reportProblem:
            pendingCloseDisposition = .none
            if let handler = failureReportHandler {
                handler(incidentDraft, false)
            } else {
                ErrorFeedback.report(incidentDraft, review: false, failure: { failedDraft in
                    ErrorFeedback.showDraft(failedDraft, failed: true)
                })
            }
        case .discardAndClose:
            Self.unresolvedFailedSpillByIncident.removeValue(forKey: draft.incident.id)
            // H17-02, H21-03, H24-02: Limit the oversized-close warning's Discard Edits action
            // strictly to unsaved local edits and files positively owned by THIS cancelled attempt —
            // NEVER clear protection or run directory-wide deletion when inventory is uncertain or
            // pre-existing/adopted drafts may exist on disk! Full draft deletion belongs strictly to
            // explicit parent Discard Draft (`discardArchivedMaterials`).
            var keepFilenames = Self.protectedFilenames(for: draft.incident.id)
            if let adopted = adoptedBackingSpillOnDisk {
                keepFilenames.insert(adopted.filename)
            }
            discardUnsavedKeepFilenames = keepFilenames
            pendingCloseDisposition = .discardUnsavedOnly
            window?.close()
        }
    }

    private static func textCoverageSignature(_ text: String) -> String {
        FeedbackAttachmentClient.digest(Data(text.utf8))
    }

    private func allPopulatedSlotCoverageSignatures() -> Set<String> {
        var sigs: Set<String> = []
        if !sampleSlot.text.isEmpty { sigs.insert(Self.textCoverageSignature(sampleSlot.text)) }
        if let doc = documentSlot, !doc.text.isEmpty { sigs.insert(Self.textCoverageSignature(doc.text)) }
        if let prev = previousDocumentSlot, !prev.text.isEmpty { sigs.insert(Self.textCoverageSignature(prev.text)) }
        for alt in retainedAlternates {
            if !alt.sampleSlot.text.isEmpty { sigs.insert(Self.textCoverageSignature(alt.sampleSlot.text)) }
            if let doc = alt.documentSlot, !doc.text.isEmpty { sigs.insert(Self.textCoverageSignature(doc.text)) }
            if let prev = alt.previousDocumentSlot, !prev.text.isEmpty { sigs.insert(Self.textCoverageSignature(prev.text)) }
        }
        return sigs
    }

    private func hasAnySelectedLocalResources() -> Bool {
        !(documentSlot?.resources.isEmpty ?? true)
            || !(previousDocumentSlot?.resources.isEmpty ?? true)
            || retainedAlternates.contains(where: {
                !($0.documentSlot?.resources.isEmpty ?? true)
                    || !($0.previousDocumentSlot?.resources.isEmpty ?? true)
            })
    }

    private func hasAnyUnsavedNotesOrCustomDiagnostics() -> Bool {
        if !draft.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        // H35-02: Treat user-edited custom diagnostics as unsaved content even when
        // `includeDiagnostics` is unchecked so quit still spills them privately (while keeping
        // `diagnostics.txt` empty in any exported ZIP).
        if draft.userEditedDiagnostics || (draft.includeDiagnostics && draft.customDiagnostics != nil) { return true }
        // H22-01 & H35-02: Include unsaved alternate notes and edited custom diagnostics!
        for alt in retainedAlternates {
            if !alt.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            if alt.userEditedDiagnostics || (alt.includeDiagnostics && alt.customDiagnostics != nil) { return true }
        }
        return false
    }

    /// Groups recorded manual rescue destinations by required content digest so quit accepts
    /// coverage whenever AT LEAST ONE verified destination survives per required digest (`H24-13`).
    private func survivingRescuedEntriesByDigestForCurrentRevision() -> [String: [DurableManualSaveEntry]]? {
        guard let rescued = durablyRescuedCompleteFingerprint,
              rescued == currentPersistedEditFingerprint() else {
            return nil
        }
        let populated = allPopulatedSlotCoverageSignatures()
        guard !populated.isEmpty else { return nil }
        guard !hasAnySelectedLocalResources(), !hasAnyUnsavedNotesOrCustomDiagnostics() else {
            return nil
        }
        var grouped: [String: [DurableManualSaveEntry]] = [:]
        for entry in durablySavedByDestination.values where populated.contains(entry.contentDigest) {
            grouped[entry.contentDigest, default: []].append(entry)
        }
        for digest in populated {
            guard let bucket = grouped[digest], !bucket.isEmpty else {
                return nil
            }
        }
        return grouped
    }

    private func isCurrentRevisionFullyRescuedByManualSave() -> Bool {
        survivingRescuedEntriesByDigestForCurrentRevision() != nil
    }

    private func recordDurableCoverage(
        forText text: String,
        at url: URL,
        fileRevision: BoundedFileReader.FileRevisionSnapshot?,
        archiveDigestSHA256: String?,
        expectedPlainTextByteCount: Int?,
        requiresDiskSurvivalCheck: Bool
    ) {
        guard !text.isEmpty else { return }
        let destKey = url.standardizedFileURL.path
        let digest = Self.textCoverageSignature(text)
        durablySavedByDestination[destKey] = DurableManualSaveEntry(
            destinationKey: destKey,
            destinationURL: url,
            contentDigest: digest,
            fileRevision: fileRevision,
            archiveDigestSHA256: archiveDigestSHA256,
            expectedPlainTextByteCount: expectedPlainTextByteCount,
            requiresDiskSurvivalCheck: requiresDiskSurvivalCheck
        )
        recomputeDurableRescueCoverage()
    }

    private func revokeDurableCoverage(forDestination url: URL) {
        let destKey = url.standardizedFileURL.path
        guard durablySavedByDestination.removeValue(forKey: destKey) != nil else { return }
        recomputeDurableRescueCoverage()
    }

    private func recomputeDurableRescueCoverage() {
        let populated = allPopulatedSlotCoverageSignatures()
        let coveredDigests = Set(durablySavedByDestination.values.map(\.contentDigest))
        let allCovered = !populated.isEmpty
            && populated.isSubset(of: coveredDigests)
            && !hasAnySelectedLocalResources()
            && !hasAnyUnsavedNotesOrCustomDiagnostics()
        if allCovered {
            durablyRescuedCompleteFingerprint = currentPersistedEditFingerprint()
            Self.unresolvedFailedSpillByIncident.removeValue(forKey: draft.incident.id)
        } else {
            durablyRescuedCompleteFingerprint = nil
            if hadSpillSaveFailureBeforeManualRescue {
                Self.unresolvedFailedSpillByIncident[draft.incident.id] = Self.UnresolvedSpillFailureMarker(
                    batchID: Self.currentSpillSaveBatchID,
                    token: nil
                )
            }
        }
    }

    private func registerTerminationWaitForInFlightProbe() {
        guard !isClosed, (!hasCompletedInitialSpillProbe || isSpillRestoreInFlight) else { return }
        let token = Self.beginTrackedSpillSave(for: draft.incident.id, isProbeWait: true)
        terminationProbeWaitTokens.append(token)
    }

    private func completeTerminationProbeWaitIfNeeded() {
        guard !terminationProbeWaitTokens.isEmpty else { return }
        let tokens = terminationProbeWaitTokens
        terminationProbeWaitTokens.removeAll()
        let id = draft.incident.id
        // Re-evaluate dirty/oversized revisions BEFORE finishing the probe-wait tokens so any
        // newly launched spill save allocates its own tracked token before `activeSpillSaveTokens`
        // can drain to empty (H21-04).
        if !isClosed {
            _ = startSpillSaveIfNeededForTermination()
        }
        for token in tokens {
            Self.finishTrackedSpillSave(token, incidentID: id, durableForLatestRevision: true)
        }
    }

    private func matchesBackingState(_ state: PreservedMaterialState, backing: PreservedMaterialState) -> Bool {
        state.matchesContentAndParentOwner(of: backing)
    }

    /// Initiates a tracked asynchronous spill save or off-main verification on app termination:
    /// - Verifies adopted/protected backing files off-main before approving clean quit (`H24-11`),
    ///   saving a fresh exclusive copy alongside any externally replaced file so BOTH survive!
    /// - Verifies plain-text rescue bytes against recorded SHA-256 off-main (`H24-05`) and accepts
    ///   coverage whenever at least one verified copy survives per required digest (`H24-13`)!
    /// - Coordinates publication and predecessor retirement via `SpillCommitArbiter` (`H24-01`, `H24-03`, `H24-12`).
    @discardableResult
    internal func startSpillSaveIfNeededForTermination() -> Bool {
        guard !isClosed, !isSpillSaveInFlight, hasCompletedInitialSpillProbe, !isSpillRestoreInFlight else {
            return false
        }
        // H34-02: Sync any live parent general-report notes/diagnostics before saving on quit or
        // Restart Now so fresh short samples (<24 MiB) and parent edits survive relaunch together.
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        let state = currentPreservedStateSnapshot()
        let id = draft.incident.id
        var extraProtected: Set<String> = []
        if hasProtectedUnreadableSpill || hasSpillConflict {
            extraProtected.insert(Self.primarySpillFilename(for: id))
        }
        let protectedForIncident = Self.protectedFilenames(for: id, extraProtected: extraProtected)
        let requireExclusive = hasUncertainSpillInventory || Self.hasUncertainInventory(for: id)

        // Identify if the editor matches an adopted or protected backing file on disk that MUST
        // be verified off-main before skipping persistence (`H24-11`).
        var backingToVerify: (filename: String, expectedState: PreservedMaterialState)? = nil
        if let adopted = adoptedBackingSpillOnDisk, matchesBackingState(state, backing: adopted.state) {
            backingToVerify = (adopted.filename, adopted.state)
        } else if !protectedForIncident.isEmpty,
                  let matchedProtected = protectedDiskSnapshotsOnOpen.first(where: {
                      protectedForIncident.contains($0.filename) && matchesBackingState(state, backing: $0.state)
                  }) {
            backingToVerify = (matchedProtected.filename, matchedProtected.state)
        }

        let isOversized = state.approximateByteSize > Self.maxPreservedByteBudget
        let isDirtyRestoredSpill = (adoptedBackingSpillOnDisk != nil)
            || (pendingMissingBackingFilename != nil)
            || (hasDirtyOriginFromProtectedDiskSpill && backingToVerify == nil)
        let hasFreshUserEditedContent = hasUserEditedLocalMaterials
            || !state.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || state.userEditedDiagnostics
            || !state.allAlternates.isEmpty
        guard backingToVerify != nil || isOversized || isDirtyRestoredSpill || hasFreshUserEditedContent else {
            return false
        }

        let groupedRescuedEntries = survivingRescuedEntriesByDigestForCurrentRevision()
        isSpillSaveInFlight = true
        spillSaveOperationToken &+= 1
        let capturedSaveOpToken = spillSaveOperationToken
        let arbiter = Self.beginSpillCommitArbiter(for: id)
        activeSpillCommitArbiter = arbiter
        activeSpillSavePendingState = state
        let saveToken = Self.beginTrackedSpillSave(for: id)
        activeTrackedSpillSaveToken = saveToken
        updateActionAvailability()
        let capturedFingerprint = currentPersistedEditFingerprint()
        let dir = Self.spillDirectory
        let maxEntry = Self.maxSpillEntryBytes
        let maxTotal = Self.maxSpillTotalBytes
        let pendingCleanupNames = Self.pendingSiblingCleanupFilenames(for: id)
        let allowedRetirable: Set<String> = (protectedForIncident.isEmpty && !requireExclusive && backingToVerify == nil)
            ? Set([adoptedBackingSpillOnDisk?.filename].compactMap { $0 })
            : []
        var expectedRetirableIdentities: [String: RetirableSpillIdentity] = [:]
        if let adopted = adoptedBackingSpillOnDisk, allowedRetirable.contains(adopted.filename) {
            expectedRetirableIdentities[adopted.filename] = RetirableSpillIdentity(
                stateVersion: adopted.state.stateVersion,
                fileRevision: adopted.fileRevision
            )
        }
        let redundancy = Self.captureQuotaRedundancySnapshot(
            writingIncidentID: id,
            protectedIncidentFilenames: protectedForIncident,
            isTerminationBatch: true
        )
        let reader = Self.spillFileReaderForTesting
        let writer = Self.spillFileWriterForTesting
        let remover = Self.spillFileRemoverForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting

        activeSpillSaveWatchdog?.cancel()
        let terminationWatchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.spillSaveOperationToken == capturedSaveOpToken, self.isSpillSaveInFlight else { return }
            // H26-20: Use the worker-captured file revision from the arbiter without blocking main on `lstat`.
            let committedInfo = Self.cancelOrMarkTimedOutSpillCommitArbiter(arbiter)
            if self.activeSpillCommitArbiter === arbiter { self.activeSpillCommitArbiter = nil }
            let stalledWorkerID = self.activeSpillSaveWorkerID
            self.activeSpillSaveWorkerID = nil
            self.activeSpillSavePendingState = nil
            self.spillSaveOperationToken &+= 1
            let postWatchdogOpToken = self.spillSaveOperationToken
            self.isSpillSaveInFlight = false
            if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
            Self.rotateSpillIOQueueAfterTimeout(forWorkerID: stalledWorkerID)
            if let committedInfo {
                Self.incidentsWithSpillFiles.insert(id)
                self.adoptedBackingSpillOnDisk = (
                    filename: committedInfo.url.lastPathComponent,
                    state: state,
                    fileRevision: committedInfo.fileRevision
                )
                self.hasDirtyOriginFromProtectedDiskSpill = false
                self.pendingMissingBackingFilename = nil
                if committedInfo.fileRevision == nil {
                    self.scheduleBackgroundBackingRevisionRefresh(
                        for: committedInfo.url,
                        expectedOpToken: postWatchdogOpToken
                    )
                }
                Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: self.currentPersistedEditFingerprint() == capturedFingerprint)
            } else {
                self.hadSpillSaveFailureBeforeManualRescue = true
                self.setStatus(.key("Automatic local storage failed. Save a manual copy, keep this window open, or discard these edits.", tone: .warning))
                Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: false)
            }
            self.updateActionAvailability()
        }
        activeSpillSaveWatchdog = terminationWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: terminationWatchdog)

        let workerID = Self.enqueueSpillWork { [weak self] _ in
            defer { Self.finishSpillCommitArbiter(arbiter) }

            // H24-11: Verify backing file identity/content off-main before approving clean quit!
            var effectiveProtectedForWrite = protectedForIncident
            var effectiveRequireExclusive = requireExclusive
            var backingReplacedState: (filename: String, state: PreservedMaterialState)? = nil
            if let backing = backingToVerify {
                let backingURL = dir.appendingPathComponent(backing.filename)
                switch Self.loadSpillStateOnWorker(at: backingURL, maxTotalBytes: maxTotal, reader: reader) {
                case .restored(let diskState, _, _):
                    // R45 Host F-05: Compare normalized parent-owner slot alongside primary and
                    // alternate content so a backing replaced with a different owner mapping is not
                    // falsely accepted as durable at quit.
                    if backing.expectedState.matchesContentAndParentOwner(of: diskState) {
                        DispatchQueue.main.async {
                            guard let self else {
                                Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: true)
                                return
                            }
                            guard self.spillSaveOperationToken == capturedSaveOpToken else { return }
                            self.activeSpillSaveWatchdog?.cancel()
                            self.activeSpillSaveWatchdog = nil
                            if self.activeSpillCommitArbiter === arbiter { self.activeSpillCommitArbiter = nil }
                            self.activeSpillSaveWorkerID = nil
                            self.activeSpillSavePendingState = nil
                            if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                            self.isSpillSaveInFlight = false
                            self.updateActionAvailability()
                            let matchesLatestEdits = !self.isClosed && (self.currentPersistedEditFingerprint() == capturedFingerprint)
                            Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: matchesLatestEdits)
                        }
                        return
                    }
                    // External replacement detected at `backing.filename`: protect the replaced file
                    // and persist our live editor copy to an exclusive fresh spill so BOTH survive!
                    effectiveProtectedForWrite.insert(backing.filename)
                    effectiveRequireExclusive = true
                    backingReplacedState = (backing.filename, diskState)
                case .absent:
                    effectiveRequireExclusive = true
                case .unreadable:
                    effectiveProtectedForWrite.insert(backing.filename)
                    effectiveRequireExclusive = true
                }
            }

            // H24-05 & H24-13: Group manual rescues by required content digest and verify BOTH
            // archive SHA-256 AND plain-text bytes against recorded digest off-main!
            var deadDestinationKeys: [String] = []
            if let groupedRescuedEntries {
                var allRequiredDigestsCovered = true
                for (_, bucket) in groupedRescuedEntries {
                    var bucketHasSurviving = false
                    for entry in bucket {
                        let entryValid: Bool = {
                            guard entry.requiresDiskSurvivalCheck else { return true }
                            guard let expectedRev = entry.fileRevision,
                                  let liveRev = PrivateFileWriter.lstatRevision(at: entry.destinationURL),
                                  liveRev == expectedRev else {
                                return false
                            }
                            if let expectedArchiveDigest = entry.archiveDigestSHA256 {
                                guard let bytes = try? BoundedFileReader.read(
                                    entry.destinationURL,
                                    maxBytes: FeedbackAttachmentJob.maxArchiveBytes,
                                    rejectSymlink: true
                                ), FeedbackAttachmentClient.digest(bytes) == expectedArchiveDigest else {
                                    return false
                                }
                            } else if let expectedByteCount = entry.expectedPlainTextByteCount {
                                // H24-05: Always read & verify plain-text rescue bytes against SHA-256!
                                guard let bytes = try? BoundedFileReader.read(
                                    entry.destinationURL,
                                    maxBytes: max(1, expectedByteCount),
                                    rejectSymlink: true
                                ), bytes.count == expectedByteCount,
                                   FeedbackAttachmentClient.digest(bytes) == entry.contentDigest else {
                                    return false
                                }
                            }
                            return true
                        }()
                        if entryValid {
                            bucketHasSurviving = true
                        } else {
                            deadDestinationKeys.append(entry.destinationKey)
                        }
                    }
                    if !bucketHasSurviving {
                        allRequiredDigestsCovered = false
                    }
                }
                if allRequiredDigestsCovered {
                    let prunedKeys = deadDestinationKeys
                    DispatchQueue.main.async {
                        guard let self else {
                            Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: true)
                            return
                        }
                        for key in prunedKeys {
                            self.durablySavedByDestination.removeValue(forKey: key)
                        }
                        if !prunedKeys.isEmpty {
                            self.recomputeDurableRescueCoverage()
                        }
                        guard self.spillSaveOperationToken == capturedSaveOpToken else { return }
                        self.activeSpillSaveWatchdog?.cancel()
                        self.activeSpillSaveWatchdog = nil
                        if self.activeSpillCommitArbiter === arbiter { self.activeSpillCommitArbiter = nil }
                        self.activeSpillSaveWorkerID = nil
                        self.activeSpillSavePendingState = nil
                        if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                        self.isSpillSaveInFlight = false
                        self.updateActionAvailability()
                        let matchesLatestEdits = !self.isClosed && (self.currentPersistedEditFingerprint() == capturedFingerprint)
                        Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: matchesLatestEdits)
                    }
                    return
                }
            }

            let effectiveRedundancy = QuotaRedundancySnapshot(
                protectedFilenames: redundancy.protectedFilenames.union(effectiveProtectedForWrite),
                backedVersionByFilename: redundancy.backedVersionByFilename,
                backedVersionByIncidentPrefix: redundancy.backedVersionByIncidentPrefix
            )
            let outcome = Self.writeSpillStateOnWorker(
                state,
                for: id,
                protectedIncidentFilenames: effectiveProtectedForWrite,
                allowedRetirableFilenames: effectiveRequireExclusive ? [] : allowedRetirable,
                expectedRetirableIdentities: effectiveRequireExclusive ? [:] : expectedRetirableIdentities,
                pendingCleanupDebtNames: pendingCleanupNames,
                requireExclusiveFreshDestination: effectiveRequireExclusive,
                commitArbiter: arbiter,
                useExclusiveVersionedFilename: true,
                dir: dir,
                maxEntryBytes: maxEntry,
                maxTotalBytes: maxTotal,
                redundancy: effectiveRedundancy,
                reader: reader,
                writer: writer,
                remover: remover,
                enumerator: enumerator
            )
            var wroteURL: URL? = nil
            var wroteFileRev: BoundedFileReader.FileRevisionSnapshot? = nil
            var failedRetirements: [PendingSiblingCleanupItem] = []
            var unexpectedSiblings: [String] = []
            if case .succeeded(let targetURL, let fileRev, _, let failed, let unexpected) = outcome {
                wroteURL = targetURL
                wroteFileRev = fileRev
                failedRetirements = failed
                unexpectedSiblings = unexpected
            }
            let committedIrrevocably = Self.isSpillCommitArbiterCommitted(arbiter)
            let prunedKeys = deadDestinationKeys
            DispatchQueue.main.async {
                guard let self else {
                    if wroteURL != nil, committedIrrevocably {
                        Self.incidentsWithSpillFiles.insert(id)
                        Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                    }
                    Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: wroteURL != nil && committedIrrevocably)
                    return
                }
                for key in prunedKeys {
                    self.durablySavedByDestination.removeValue(forKey: key)
                }
                if !prunedKeys.isEmpty {
                    self.recomputeDurableRescueCoverage()
                }
                guard self.spillSaveOperationToken == capturedSaveOpToken else {
                    // H24-01: Never delete an irrevocably committed replacement!
                    if let wroteURL, committedIrrevocably {
                        Self.incidentsWithSpillFiles.insert(id)
                        if self.adoptedBackingSpillOnDisk == nil {
                            self.adoptedBackingSpillOnDisk = (
                                filename: wroteURL.lastPathComponent,
                                state: state,
                                fileRevision: wroteFileRev
                            )
                            self.hasDirtyOriginFromProtectedDiskSpill = false
                        }
                        Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                    }
                    return
                }
                self.activeSpillSaveWatchdog?.cancel()
                self.activeSpillSaveWatchdog = nil
                if self.activeSpillCommitArbiter === arbiter { self.activeSpillCommitArbiter = nil }
                self.activeSpillSaveWorkerID = nil
                self.activeSpillSavePendingState = nil
                if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                self.isSpillSaveInFlight = false
                self.updateActionAvailability()
                if let replaced = backingReplacedState {
                    var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                    rec.protectedFilenames.insert(replaced.filename)
                    Self.spillProtectionByIncident[id] = rec
                    self.hasSpillConflict = true
                    self.pendingPrimarySpillConflictState = replaced.state
                    self.presentConflictSpillRecovery(diskCount: 1, hasUnsavedLocalEdit: true)
                }
                if let wroteURL {
                    Self.incidentsWithSpillFiles.insert(id)
                    if let writtenVer = state.stateVersion {
                        Self.durableClosedStateVersionByIncident[id] = writtenVer
                    }
                    if !unexpectedSiblings.isEmpty {
                        var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                        rec.protectedFilenames.formUnion(unexpectedSiblings)
                        Self.spillProtectionByIncident[id] = rec
                        self.hasSpillConflict = true
                        self.presentConflictSpillRecovery(diskCount: unexpectedSiblings.count + 1, hasUnsavedLocalEdit: false)
                    }
                    Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                    Self.recordSpillSummary(
                        Self.spillSummary(for: state),
                        for: id,
                        mergeWithExisting: !effectiveProtectedForWrite.isEmpty || effectiveRequireExclusive || !unexpectedSiblings.isEmpty
                    )
                    self.adoptedBackingSpillOnDisk = (
                        filename: wroteURL.lastPathComponent,
                        state: state,
                        fileRevision: wroteFileRev
                    )
                    self.hasDirtyOriginFromProtectedDiskSpill = false
                    self.pendingMissingBackingFilename = nil
                    if let v = state.stateVersion {
                        Self.activeEditorAdoptedSlotVersions[id] = [wroteURL.lastPathComponent: v]
                    }
                } else {
                    self.hadSpillSaveFailureBeforeManualRescue = true
                }
                let matchesLatestEdits = !self.isClosed && (self.currentPersistedEditFingerprint() == capturedFingerprint)
                Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: (wroteURL != nil) && matchesLatestEdits)
            }
        }
        activeSpillSaveWorkerID = workerID
        Self.attachWorkerID(workerID, to: arbiter)
        return true
    }

    private func presentExternalBackingDeletionReconciliation(
        filename: String,
        sender: NSWindow,
        capturedFingerprint: PersistedEditFingerprint
    ) {
        guard !isClosed, currentPersistedEditFingerprint() == capturedFingerprint else { return }
        adoptedBackingSpillOnDisk = nil
        pendingMissingBackingFilename = filename
        let choice: BackingDivergenceChoice
        if let hook = Self.confirmBackingFileDivergenceForTesting {
            choice = hook(self, .deleted(filename: filename))
        } else if FeedbackPanelStyle.isRunningUnderXCTest {
            choice = .keepOpen
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = ErrorFeedback.text("Saved draft file was removed on disk")
            alert.informativeText = ErrorFeedback.text("The previously saved draft file on disk is no longer present. Save your current copy, keep this window open, or accept the external deletion.")
            alert.addButton(withTitle: ErrorFeedback.text("Save Current Copy"))
            alert.addButton(withTitle: ErrorFeedback.text("Keep Open"))
            alert.addButton(withTitle: ErrorFeedback.text("Accept External Deletion"))
            switch alert.runModal() {
            case .alertFirstButtonReturn: choice = .saveCurrentCopy
            case .alertThirdButtonReturn: choice = .acceptExternalDeletion
            default: choice = .keepOpen
            }
        }
        switch choice {
        case .acceptExternalDeletion:
            let id = draft.incident.id
            pendingMissingBackingFilename = nil
            hasDirtyOriginFromProtectedDiskSpill = false
            Self.unresolvedFailedSpillByIncident.removeValue(forKey: id)
            let keepNames = Self.protectedFilenames(for: id)
            if keepNames.isEmpty && !Self.hasUncertainInventory(for: id) && Self.pendingSiblingCleanupItems(for: id).isEmpty {
                Self.incidentsWithSpillFiles.remove(id)
                Self.spillSummaryByIncident.removeValue(forKey: id)
            }
            discardUnsavedKeepFilenames = keepNames
            pendingCloseDisposition = .discardUnsavedOnly
            sender.close()
        case .saveCurrentCopy:
            startSpillSaveForClose(sender: sender, forcePersistEvenIfSmall: true)
        case .keepOpen:
            // H26-18: Preserve pending missing-backing divergence state so a subsequent close
            // re-prompts and quit saves a fresh copy instead of caching only in RAM!
            pendingMissingBackingFilename = filename
            hasDirtyOriginFromProtectedDiskSpill = true
            setStatus(.key("The previously saved draft file on disk was removed. Your current edits remain open in this window.", tone: .warning))
        }
    }

    private func startSpillSaveForClose(sender: NSWindow, forcePersistEvenIfSmall: Bool = false) {
        let state = currentPreservedStateSnapshot()
        let id = draft.incident.id
        var extraProtected: Set<String> = []
        if hasProtectedUnreadableSpill || hasSpillConflict {
            extraProtected.insert(Self.primarySpillFilename(for: id))
        }
        let protectedForIncident = Self.protectedFilenames(for: id, extraProtected: extraProtected)
        let requireExclusive = hasUncertainSpillInventory || Self.hasUncertainInventory(for: id) || forcePersistEvenIfSmall
        let allowedRetirable: Set<String> = (protectedForIncident.isEmpty && !requireExclusive)
            ? Set([adoptedBackingSpillOnDisk?.filename].compactMap { $0 })
            : []
        var expectedRetirableIdentities: [String: RetirableSpillIdentity] = [:]
        if let adopted = adoptedBackingSpillOnDisk, allowedRetirable.contains(adopted.filename) {
            expectedRetirableIdentities[adopted.filename] = RetirableSpillIdentity(
                stateVersion: adopted.state.stateVersion,
                fileRevision: adopted.fileRevision
            )
        }
        let pendingCleanupNames = Self.pendingSiblingCleanupFilenames(for: id)

        isSpillSaveInFlight = true
        spillSaveOperationToken &+= 1
        let capturedSaveOpToken = spillSaveOperationToken
        let arbiter = Self.beginSpillCommitArbiter(for: id)
        activeSpillCommitArbiter = arbiter
        activeSpillSavePendingState = state
        let saveToken = Self.beginTrackedSpillSave(for: id)
        activeTrackedSpillSaveToken = saveToken
        updateActionAvailability()
        let capturedFingerprint = currentPersistedEditFingerprint()
        let dir = Self.spillDirectory
        let maxEntry = Self.maxSpillEntryBytes
        let maxTotal = Self.maxSpillTotalBytes
        let redundancy = Self.captureQuotaRedundancySnapshot(
            writingIncidentID: id,
            protectedIncidentFilenames: protectedForIncident
        )
        let reader = Self.spillFileReaderForTesting
        let writer = Self.spillFileWriterForTesting
        let remover = Self.spillFileRemoverForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        setStatus(.key("Preparing current document…"))

        activeSpillSaveWatchdog?.cancel()
        let spillSaveWatchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.spillSaveOperationToken == capturedSaveOpToken, self.isSpillSaveInFlight else { return }
            // H24-01 & H26-20: Use the worker-captured file revision from the arbiter without
            // blocking the main thread on `lstat`!
            let committedInfo = Self.cancelOrMarkTimedOutSpillCommitArbiter(arbiter)
            if self.activeSpillCommitArbiter === arbiter { self.activeSpillCommitArbiter = nil }
            let stalledWorkerID = self.activeSpillSaveWorkerID
            self.activeSpillSaveWorkerID = nil
            self.activeSpillSavePendingState = nil
            self.spillSaveOperationToken &+= 1
            let postWatchdogOpToken = self.spillSaveOperationToken
            self.isSpillSaveInFlight = false
            if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
            self.setStatus(.none)
            self.updateActionAvailability()
            Self.rotateSpillIOQueueAfterTimeout(forWorkerID: stalledWorkerID)
            if let committedInfo {
                // Replacement is ALREADY irrevocably committed on disk! Adopt it and NEVER unlink it!
                Self.incidentsWithSpillFiles.insert(id)
                Self.recordSpillSummary(
                    Self.spillSummary(for: state),
                    for: id,
                    mergeWithExisting: !protectedForIncident.isEmpty || requireExclusive
                )
                self.adoptedBackingSpillOnDisk = (
                    filename: committedInfo.url.lastPathComponent,
                    state: state,
                    fileRevision: committedInfo.fileRevision
                )
                self.hasDirtyOriginFromProtectedDiskSpill = false
                self.pendingMissingBackingFilename = nil
                if committedInfo.fileRevision == nil {
                    self.scheduleBackgroundBackingRevisionRefresh(
                        for: committedInfo.url,
                        expectedOpToken: postWatchdogOpToken
                    )
                }
                if let v = state.stateVersion {
                    Self.activeEditorAdoptedSlotVersions[id] = [committedInfo.url.lastPathComponent: v]
                }
                let matchesLatest = (self.currentPersistedEditFingerprint() == capturedFingerprint)
                Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: matchesLatest)
                self.setStatus(.key("Your latest draft was saved, but an older temporary copy could not be removed from disk. Retry cleanup when ready.", tone: .warning))
                return
            }
            self.hadSpillSaveFailureBeforeManualRescue = true
            Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: false)
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            guard self.currentPersistedEditFingerprint() == capturedFingerprint else { return }
            self.presentOversizedCloseRecovery(
                spillOutcome: .ioFailed(timeoutErr),
                budgetOutcome: .indeterminate(timeoutErr),
                capturedFingerprint: capturedFingerprint
            )
        }
        activeSpillSaveWatchdog = spillSaveWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: spillSaveWatchdog)

        let workerID = Self.enqueueSpillWork { [weak self] _ in
            defer { Self.finishSpillCommitArbiter(arbiter) }
            let outcome = Self.writeSpillStateOnWorker(
                state,
                for: id,
                protectedIncidentFilenames: protectedForIncident,
                allowedRetirableFilenames: allowedRetirable,
                expectedRetirableIdentities: expectedRetirableIdentities,
                pendingCleanupDebtNames: pendingCleanupNames,
                requireExclusiveFreshDestination: requireExclusive,
                commitArbiter: arbiter,
                useExclusiveVersionedFilename: true,
                dir: dir,
                maxEntryBytes: maxEntry,
                maxTotalBytes: maxTotal,
                redundancy: redundancy,
                reader: reader,
                writer: writer,
                remover: remover,
                enumerator: enumerator
            )
            var wroteURL: URL? = nil
            var wroteFileRev: BoundedFileReader.FileRevisionSnapshot? = nil
            var failedRetirements: [PendingSiblingCleanupItem] = []
            var unexpectedSiblings: [String] = []
            if case .succeeded(let targetURL, let fileRev, _, let failed, let unexpected) = outcome {
                wroteURL = targetURL
                wroteFileRev = fileRev
                failedRetirements = failed
                unexpectedSiblings = unexpected
            }
            let committedIrrevocably = Self.isSpillCommitArbiterCommitted(arbiter)
            DispatchQueue.main.async {
                guard let self else {
                    // H24-01 & H24-14: Never unlink an irrevocably committed file, and never mutate
                    // state if `saveToken` was already settled!
                    if let wroteURL, committedIrrevocably {
                        Self.incidentsWithSpillFiles.insert(id)
                        Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                    }
                    Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: wroteURL != nil && committedIrrevocably)
                    return
                }
                guard self.spillSaveOperationToken == capturedSaveOpToken else {
                    // H24-01: Watchdog already settled after commit became irrevocable -> preserve `wroteURL`!
                    if let wroteURL, committedIrrevocably {
                        Self.incidentsWithSpillFiles.insert(id)
                        if self.adoptedBackingSpillOnDisk == nil {
                            self.adoptedBackingSpillOnDisk = (
                                filename: wroteURL.lastPathComponent,
                                state: state,
                                fileRevision: wroteFileRev
                            )
                            self.hasDirtyOriginFromProtectedDiskSpill = false
                        } else if self.adoptedBackingSpillOnDisk?.filename != wroteURL.lastPathComponent {
                            var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                            rec.protectedFilenames.insert(wroteURL.lastPathComponent)
                            Self.spillProtectionByIncident[id] = rec
                        }
                        if !unexpectedSiblings.isEmpty {
                            var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                            rec.protectedFilenames.formUnion(unexpectedSiblings)
                            Self.spillProtectionByIncident[id] = rec
                            self.hasSpillConflict = true
                            self.presentConflictSpillRecovery(diskCount: unexpectedSiblings.count + 1, hasUnsavedLocalEdit: false)
                        }
                        Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                    }
                    return
                }
                self.activeSpillSaveWatchdog?.cancel()
                self.activeSpillSaveWatchdog = nil
                if self.activeSpillCommitArbiter === arbiter { self.activeSpillCommitArbiter = nil }
                self.activeSpillSaveWorkerID = nil
                self.activeSpillSavePendingState = nil
                if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                self.isSpillSaveInFlight = false
                self.updateActionAvailability()
                if let wroteURL {
                    Self.incidentsWithSpillFiles.insert(id)
                    if let writtenVer = state.stateVersion {
                        Self.durableClosedStateVersionByIncident[id] = writtenVer
                    }
                    if !unexpectedSiblings.isEmpty {
                        var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                        rec.protectedFilenames.formUnion(unexpectedSiblings)
                        Self.spillProtectionByIncident[id] = rec
                        self.hasSpillConflict = true
                        self.presentConflictSpillRecovery(diskCount: unexpectedSiblings.count + 1, hasUnsavedLocalEdit: false)
                    }
                    Self.recordPendingSiblingCleanupItems(failedRetirements, for: id)
                    Self.recordSpillSummary(
                        Self.spillSummary(for: state),
                        for: id,
                        mergeWithExisting: !protectedForIncident.isEmpty || requireExclusive || !unexpectedSiblings.isEmpty
                    )
                    self.adoptedBackingSpillOnDisk = (
                        filename: wroteURL.lastPathComponent,
                        state: state,
                        fileRevision: wroteFileRev
                    )
                    self.hasDirtyOriginFromProtectedDiskSpill = false
                    self.pendingMissingBackingFilename = nil
                    if let v = state.stateVersion {
                        Self.activeEditorAdoptedSlotVersions[id] = [wroteURL.lastPathComponent: v]
                    }
                    self.hadSpillSaveFailureBeforeManualRescue = false
                } else {
                    self.hadSpillSaveFailureBeforeManualRescue = true
                }
                guard !self.isClosed else {
                    Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: wroteURL != nil)
                    return
                }
                let matchesLatestEdits = (self.currentPersistedEditFingerprint() == capturedFingerprint)
                Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: (wroteURL != nil) && matchesLatestEdits)
                if wroteURL != nil {
                    Self.preservedStates.removeValue(forKey: id)
                    Self.spillingEvictedStates.removeValue(forKey: id)
                    Self.preservedOrder.removeAll { $0 == id }
                    // H24-03, H24-12 & R44 Host F-03: If unexpected concurrent siblings were discovered,
                    // predecessor cleanup failed, or persisted state changed while closing (including
                    // parent edits targeting an inactive alternate owner), keep the window open and
                    // mark the completed write non-durable so quit is held cleanly without losing edits!
                    if !unexpectedSiblings.isEmpty {
                        self.setStatus(.key("Another saved draft version appeared on disk. Both versions were kept; choose Resolve Drafts… to reconcile them.", tone: .warning))
                    } else if !failedRetirements.isEmpty {
                        self.setStatus(.key("Your latest draft was saved, but an older temporary copy could not be removed from disk. Retry cleanup when ready.", tone: .warning))
                    } else if matchesLatestEdits {
                        self.pendingCloseDisposition = .alreadyPreserved
                        sender.close()
                    } else {
                        self.setStatus(.none)
                    }
                    return
                }
                self.setStatus(.none)
                guard matchesLatestEdits else { return }
                self.probeCanOfferZIPOffMain { [weak self] budgetOutcome in
                    self?.presentOversizedCloseRecovery(
                        spillOutcome: outcome,
                        budgetOutcome: budgetOutcome,
                        capturedFingerprint: capturedFingerprint
                    )
                }
            }
        }
        activeSpillSaveWorkerID = workerID
        Self.attachWorkerID(workerID, to: arbiter)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if pendingCloseDisposition == .alreadyPreserved
            || pendingCloseDisposition == .discard
            || pendingCloseDisposition == .discardUnsavedOnly
            || pendingCloseDisposition == .discardManagedByCoordinator {
            return true
        }
        // H16-01, H17-05, H17-32, H22-42, H24-17: Defer closing while initial spill probe, spill retry,
        // document replacement read, or resource validation is in flight, binding deferred close to the
        // exact persisted edit fingerprint AND owning validation revision!
        if isSpillRestoreInFlight || !hasCompletedInitialSpillProbe || isChoosingDocument || isValidatingResources {
            pendingCloseAfterBusyOperation = true
            pendingCloseWindow = sender
            pendingCloseFingerprint = currentPersistedEditFingerprint()
            pendingCloseOwnerValidationRevision = validatingResourceSelectionRevision
            setStatus(.preparingDocument)
            return false
        }
        if isSpillSaveInFlight {
            return false
        }
        pendingCloseDisposition = .none
        let state = currentPreservedStateSnapshot()
        let id = draft.incident.id

        // H24-11 & H25-11: Verify backing file identity and content off-main under a tracked
        // spill-save token BEFORE releasing the last live copy on `.alreadyPreserved` so Quit
        // waits on the exact verification batch and settles immediately on match or failure!
        var extraProtected: Set<String> = []
        if hasProtectedUnreadableSpill || hasSpillConflict {
            extraProtected.insert(Self.primarySpillFilename(for: id))
        }
        let protectedForIncident = Self.protectedFilenames(for: id, extraProtected: extraProtected)
        var matchedBacking: (filename: String, state: PreservedMaterialState)? = nil
        if let adopted = adoptedBackingSpillOnDisk, matchesBackingState(state, backing: adopted.state) {
            matchedBacking = (adopted.filename, adopted.state)
        } else if !protectedForIncident.isEmpty,
                  let matchedProtected = protectedDiskSnapshotsOnOpen.first(where: {
                      protectedForIncident.contains($0.filename) && matchesBackingState(state, backing: $0.state)
                  }) {
            matchedBacking = (matchedProtected.filename, matchedProtected.state)
        }
        if let backing = matchedBacking {
            isSpillSaveInFlight = true
            spillSaveOperationToken &+= 1
            let capturedSaveOpToken = spillSaveOperationToken
            let verifySaveToken = Self.beginTrackedSpillSave(for: id)
            activeTrackedSpillSaveToken = verifySaveToken
            let capturedFingerprint = currentPersistedEditFingerprint()
            let dir = Self.spillDirectory
            let maxTotal = Self.maxSpillTotalBytes
            let reader = Self.spillFileReaderForTesting
            updateActionAvailability()
            setStatus(.key("Preparing current document…"))

            activeSpillSaveWatchdog?.cancel()
            let verifyWatchdog = DispatchWorkItem { [weak self] in
                guard let self, !self.isClosed, self.spillSaveOperationToken == capturedSaveOpToken, self.isSpillSaveInFlight else { return }
                let stalledWorkerID = self.activeSpillSaveWorkerID
                self.activeSpillSaveWorkerID = nil
                self.spillSaveOperationToken &+= 1
                self.isSpillSaveInFlight = false
                if self.activeTrackedSpillSaveToken == verifySaveToken { self.activeTrackedSpillSaveToken = nil }
                Self.rotateSpillIOQueueAfterTimeout(forWorkerID: stalledWorkerID)
                self.setStatus(.none)
                self.updateActionAvailability()
                let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                rec.protectedFilenames.insert(backing.filename)
                rec.lastError = timeoutErr
                Self.spillProtectionByIncident[id] = rec
                self.hasProtectedUnreadableSpill = true
                self.presentUnreadableSpillRecovery(error: timeoutErr)
                Self.finishTrackedSpillSave(verifySaveToken, incidentID: id, durableForLatestRevision: false)
            }
            activeSpillSaveWatchdog = verifyWatchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: verifyWatchdog)

            let workerID = Self.enqueueSpillWork { [weak self] _ in
                let backingURL = dir.appendingPathComponent(backing.filename)
                let loadOutcome = Self.loadSpillStateOnWorker(at: backingURL, maxTotalBytes: maxTotal, reader: reader)
                DispatchQueue.main.async {
                    guard let self else {
                        let matchedOnDealloc: Bool
                        if case .restored(let diskState, _, _) = loadOutcome {
                            let samePrimary = backing.state.asConflictSnapshot().matchesContent(of: diskState.asConflictSnapshot())
                            let sameAlts = backing.state.allAlternates.count == diskState.allAlternates.count
                                && zip(backing.state.allAlternates, diskState.allAlternates).allSatisfy { $0.matchesContent(of: $1) }
                            matchedOnDealloc = samePrimary && sameAlts
                        } else {
                            matchedOnDealloc = false
                        }
                        Self.finishTrackedSpillSave(verifySaveToken, incidentID: id, durableForLatestRevision: matchedOnDealloc)
                        return
                    }
                    guard !self.isClosed, self.spillSaveOperationToken == capturedSaveOpToken else {
                        Self.finishTrackedSpillSave(verifySaveToken, incidentID: id, durableForLatestRevision: false)
                        return
                    }
                    self.activeSpillSaveWatchdog?.cancel()
                    self.activeSpillSaveWatchdog = nil
                    self.activeSpillSaveWorkerID = nil
                    if self.activeTrackedSpillSaveToken == verifySaveToken { self.activeTrackedSpillSaveToken = nil }
                    self.isSpillSaveInFlight = false
                    self.setStatus(.none)
                    self.updateActionAvailability()
                    guard self.currentPersistedEditFingerprint() == capturedFingerprint else {
                        Self.finishTrackedSpillSave(verifySaveToken, incidentID: id, durableForLatestRevision: false)
                        return
                    }
                    switch loadOutcome {
                    case .restored(let diskState, _, let diskFileRev):
                        if self.matchesBackingState(diskState, backing: backing.state) {
                            self.adoptedBackingSpillOnDisk = (
                                filename: backing.filename,
                                state: diskState,
                                fileRevision: diskFileRev ?? self.adoptedBackingSpillOnDisk?.fileRevision
                            )
                            self.pendingCloseDisposition = .alreadyPreserved
                            sender.close()
                            Self.finishTrackedSpillSave(verifySaveToken, incidentID: id, durableForLatestRevision: true)
                        } else {
                            // External replacement at the same URL: protect replaced file, retain
                            // our live copy in the open editor, and surface conflict resolution!
                            var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                            rec.protectedFilenames.insert(backing.filename)
                            Self.spillProtectionByIncident[id] = rec
                            Self.incidentsWithSpillFiles.insert(id)
                            self.adoptedBackingSpillOnDisk = nil
                            self.hasDirtyOriginFromProtectedDiskSpill = true
                            self.protectedDiskSnapshotsOnOpen = [(backing.filename, diskState)]
                            self.hasSpillConflict = true
                            self.pendingPrimarySpillConflictState = diskState
                            self.pendingSecondarySpillConflictState = nil
                            self.presentConflictSpillRecovery(diskCount: 1, hasUnsavedLocalEdit: true)
                            self.setStatus(.key("The saved draft file on disk changed while this window was open. Choose Resolve Drafts… to keep both or select a version.", tone: .warning))
                            Self.finishTrackedSpillSave(verifySaveToken, incidentID: id, durableForLatestRevision: false)
                        }
                    case .absent:
                        Self.finishTrackedSpillSave(verifySaveToken, incidentID: id, durableForLatestRevision: false)
                        self.presentExternalBackingDeletionReconciliation(
                            filename: backing.filename,
                            sender: sender,
                            capturedFingerprint: capturedFingerprint
                        )
                    case .unreadable(let err, _):
                        var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                        rec.protectedFilenames.insert(backing.filename)
                        rec.lastError = err
                        Self.spillProtectionByIncident[id] = rec
                        Self.incidentsWithSpillFiles.insert(id)
                        self.adoptedBackingSpillOnDisk = nil
                        self.hasProtectedUnreadableSpill = true
                        self.presentUnreadableSpillRecovery(error: err)
                        Self.finishTrackedSpillSave(verifySaveToken, incidentID: id, durableForLatestRevision: false)
                    }
                }
            }
            activeSpillSaveWorkerID = workerID
            return false
        }

        // H26-18: Re-prompt missing-backing-file reconciliation on subsequent close after Keep Open
        // until the user explicitly accepts external deletion or saves a durable replacement!
        if let missingFilename = pendingMissingBackingFilename {
            presentExternalBackingDeletionReconciliation(
                filename: missingFilename,
                sender: sender,
                capturedFingerprint: currentPersistedEditFingerprint()
            )
            return false
        }

        // H25-08 & H26-05: Also persist dirty edits derived from protected disk versions regardless of RAM budget!
        guard state.approximateByteSize > Self.maxPreservedByteBudget
                || adoptedBackingSpillOnDisk != nil
                || hasDirtyOriginFromProtectedDiskSpill else {
            return true
        }
        startSpillSaveForClose(sender: sender)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        activeSpillProbeWatchdog?.cancel()
        activeSpillProbeWatchdog = nil
        activeDocumentChooseWatchdog?.cancel()
        activeDocumentChooseWatchdog = nil
        activeResourceValidationWatchdog?.cancel()
        activeResourceValidationWatchdog = nil
        activePrepareZIPWatchdog?.cancel()
        activePrepareZIPWatchdog = nil
        activeSpillSaveWatchdog?.cancel()
        activeSpillSaveWatchdog = nil
        let disposition = pendingCloseDisposition
        pendingCloseDisposition = .none
        pendingCloseAfterBusyOperation = false
        pendingCloseWindow = nil
        pendingCloseFingerprint = nil
        pendingCloseOwnerValidationRevision = nil
        let savedDiscardKeepFilenames = discardUnsavedKeepFilenames
        discardUnsavedKeepFilenames = []
        let ownedUnsavedFiles = spillFilesOwnedByUnsavedCloseAttempt
        spillFilesOwnedByUnsavedCloseAttempt = []
        switch disposition {
        case .alreadyPreserved:
            if let adopted = adoptedBackingSpillOnDisk {
                Self.incidentsWithSpillFiles.insert(draft.incident.id)
                Self.recordSpillSummary(
                    Self.spillSummary(for: adopted.state),
                    for: draft.incident.id,
                    mergeWithExisting: Self.hasProtectedSpill(for: draft.incident.id)
                )
                Self.closedVerifiedBackingByIncident[draft.incident.id] = ClosedVerifiedSpillBacking.from(
                    filename: adopted.filename,
                    fileRevision: adopted.fileRevision,
                    state: adopted.state
                )
            }
        case .discardUnsavedOnly:
            // H24-01 / H24-02: Cancel any still-`.active` spill arbiter (without touching any
            // already-irrevocable commit), discard ONLY in-memory edits and files positively owned
            // by THIS cancelled attempt, and NEVER delete pre-existing or unexamined disk files!
            let id = draft.incident.id
            if let arbiter = activeSpillCommitArbiter {
                _ = Self.cancelOrMarkTimedOutSpillCommitArbiter(arbiter)
                activeSpillCommitArbiter = nil
            } else {
                Self.invalidateActiveSpillCommitArbiters(for: id)
            }
            if let token = activeTrackedSpillSaveToken {
                activeTrackedSpillSaveToken = nil
                Self.finishTrackedSpillSave(token, incidentID: id, durableForLatestRevision: true)
            }
            var keepFilenames = Self.protectedFilenames(for: id).union(savedDiscardKeepFilenames)
            if let adopted = adoptedBackingSpillOnDisk {
                keepFilenames.insert(adopted.filename)
                Self.incidentsWithSpillFiles.insert(id)
                Self.recordSpillSummary(
                    Self.spillSummary(for: adopted.state),
                    for: id,
                    mergeWithExisting: Self.hasProtectedSpill(for: id)
                )
            } else if !keepFilenames.isEmpty || hasUncertainSpillInventory || Self.hasUncertainInventory(for: id) {
                Self.incidentsWithSpillFiles.insert(id)
            }
            Self.unresolvedFailedSpillByIncident.removeValue(forKey: id)
            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: id)
            Self.closedVerifiedBackingByIncident.removeValue(forKey: id)
            if Self.liveSessionDiagnosticsToggleByIncident[id]?.revision == draft.diagnosticsEditRevision {
                Self.liveSessionDiagnosticsToggleByIncident.removeValue(forKey: id)
            }
            Self.preservedStates.removeValue(forKey: id)
            Self.spillingEvictedStates.removeValue(forKey: id)
            Self.preservedOrder.removeAll { $0 == id }
            let toRemove = ownedUnsavedFiles.subtracting(keepFilenames)
            Self.scheduleRemoveSpecificSpillFilesAsync(for: id, filenames: toRemove, dir: Self.spillDirectory)
        case .discard:
            let id = draft.incident.id
            if let arbiter = activeSpillCommitArbiter {
                _ = Self.cancelOrMarkTimedOutSpillCommitArbiter(arbiter)
                activeSpillCommitArbiter = nil
            } else {
                Self.invalidateActiveSpillCommitArbiters(for: id)
            }
            if let token = activeTrackedSpillSaveToken {
                activeTrackedSpillSaveToken = nil
                Self.finishTrackedSpillSave(token, incidentID: id, durableForLatestRevision: true)
            }
            Self.unresolvedFailedSpillByIncident.removeValue(forKey: id)
            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: id)
            Self.closedVerifiedBackingByIncident.removeValue(forKey: id)
            if Self.liveSessionDiagnosticsToggleByIncident[id]?.revision == draft.diagnosticsEditRevision {
                Self.liveSessionDiagnosticsToggleByIncident.removeValue(forKey: id)
            }
            Self.preservedStates.removeValue(forKey: id)
            Self.spillingEvictedStates.removeValue(forKey: id)
            Self.preservedOrder.removeAll { $0 == id }
            if !Self.hasProtectedSpill(for: id) {
                Self.incidentsWithSpillFiles.remove(id)
                Self.spillSummaryByIncident.removeValue(forKey: id)
            }
            Self.scheduleRemoveSpecificSpillFilesAsync(for: id, filenames: ownedUnsavedFiles, dir: Self.spillDirectory)
        case .discardManagedByCoordinator:
            // H22-34 & H27-11: `discardArchivedMaterials` owns ALL disk & memory cleanup for this close.
            // Invalidate late close-verification/save callbacks and settle any active tracked save
            // token on this closing window so the discard's `cleanupToken` (allocated before close)
            // solely owns termination tracking and a stalled reader cannot trap future quits!
            let id = draft.incident.id
            spillSaveOperationToken &+= 1
            isSpillSaveInFlight = false
            activeSpillSaveWorkerID = nil
            if let arbiter = activeSpillCommitArbiter {
                _ = Self.cancelOrMarkTimedOutSpillCommitArbiter(arbiter)
                activeSpillCommitArbiter = nil
            }
            if let token = activeTrackedSpillSaveToken {
                activeTrackedSpillSaveToken = nil
                Self.finishTrackedSpillSave(token, incidentID: id, durableForLatestRevision: true)
            }
        case .none:
            preserveSlotsAsyncOnClose()
        }
        isClosed = true
        if !terminationProbeWaitTokens.isEmpty {
            let tokens = terminationProbeWaitTokens
            terminationProbeWaitTokens.removeAll()
            for token in tokens {
                Self.finishTrackedSpillSave(token, incidentID: draft.incident.id, durableForLatestRevision: true)
            }
        }
        isChoosingDocument = false
        activeDocumentChooseCancelFlag?.cancel()
        activeDocumentChooseCancelFlag = nil
        if let waiterID = pendingDocumentSlotWaiterID {
            pendingDocumentSlotWaiterID = nil
            Self.cancelQueuedMaterialReadSlotWaiter(waiterID)
        }
        pendingCoalescedDocumentURL = nil
        clearBusyDocumentStatus()
        validatingResourceSelectionRevision = nil
        activeResourceValidationCancelFlag?.cancel()
        activeResourceValidationCancelFlag = nil
        if let waiterID = pendingResourceSlotWaiterID {
            pendingResourceSlotWaiterID = nil
            Self.cancelQueuedMaterialReadSlotWaiter(waiterID)
        }
        pendingCoalescedResourceValidation = nil
        activeDocumentChooseToken &+= 1
        resourceSelectionRevision &+= 1
        suppressMaterialEditRevisionOnClose = false
        // Only cancel pre-confirmation ZIP preparation on close; let an already-confirmed
        // post-Save-Panel immutable file write finish independently via DestinationPublicationQueue (H14-13).
        invalidatePendingZIP(clearStatusMessage: false, cancelConfirmedWrite: false)
        // Release closed window controller immediately after archiving slots so burst opens never leak memory (H11-20).
        if Self.retained[draft.incident.id] === self {
            Self.retained.removeValue(forKey: draft.incident.id)
            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: draft.incident.id)
        }
        // R44 Host F-06: If unresolved preserved-conflict files remain when the material window
        // closes, hand them off to the detached recovery presenter so displaced bytes stay reachable.
        if let unresolvedConflicts = Self.unresolvedPreservedConflictsByIncident[draft.incident.id], !unresolvedConflicts.isEmpty {
            for record in unresolvedConflicts {
                if let presenter = Self.detachedPreservedConflictPresenterForTesting {
                    presenter(record)
                } else if !FeedbackPanelStyle.isRunningUnderXCTest {
                    let incident = ErrorFeedback.capture(.fileSave, stage: "material-plain-save", useCachedPreferences: true)
                    ErrorFeedback.present(
                        incident,
                        guidance: record.guidance,
                        recoveryTitle: record.recoveryTitle,
                        recovery: record.recoveryAction
                    )
                }
            }
        }
    }
}
