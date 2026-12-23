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
        var customDiagnostics: String?
        var notes: String
        var textEditRevision: UInt64

        enum CodingKeys: String, CodingKey {
            case id, sampleSlot, documentSlot, previousDocumentSlot, activeModeIndex, includeDiagnostics
            case diagnosticsEditRevision, diagnosticsContentRevision, explicitDiagnosticsChoice
            case customDiagnostics, notes, textEditRevision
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
            customDiagnostics: String?,
            notes: String,
            textEditRevision: UInt64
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
            self.customDiagnostics = customDiagnostics
            self.notes = notes
            self.textEditRevision = textEditRevision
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
            customDiagnostics = try c.decodeIfPresent(String.self, forKey: .customDiagnostics)
            notes = try c.decode(String.self, forKey: .notes)
            textEditRevision = try c.decode(UInt64.self, forKey: .textEditRevision)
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
    }

    private struct PreservedMaterialState: Codable {
        var stateVersion: UUID? = nil
        var activeSnapshotID: UUID? = nil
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
        var additionalAlternates: [RetainedConflictSnapshot] = []

        enum CodingKeys: String, CodingKey {
            case stateVersion, activeSnapshotID, sampleSlot, documentSlot, previousDocumentSlot
            case activeModeIndex, includeDiagnostics, diagnosticsEditRevision, diagnosticsContentRevision
            case explicitDiagnosticsChoice, customDiagnostics, notes, textEditRevision
            case alternateSnapshot, additionalAlternates
        }

        init(
            stateVersion: UUID? = nil,
            activeSnapshotID: UUID? = nil,
            sampleSlot: MaterialSlot,
            documentSlot: MaterialSlot?,
            previousDocumentSlot: MaterialSlot?,
            activeModeIndex: Int,
            includeDiagnostics: Bool,
            diagnosticsEditRevision: UInt64,
            diagnosticsContentRevision: UInt64,
            explicitDiagnosticsChoice: Bool,
            customDiagnostics: String?,
            notes: String,
            textEditRevision: UInt64,
            alternateSnapshot: RetainedConflictSnapshot? = nil,
            additionalAlternates: [RetainedConflictSnapshot] = []
        ) {
            self.stateVersion = stateVersion
            self.activeSnapshotID = activeSnapshotID
            self.sampleSlot = sampleSlot
            self.documentSlot = documentSlot
            self.previousDocumentSlot = previousDocumentSlot
            self.activeModeIndex = activeModeIndex
            self.includeDiagnostics = includeDiagnostics
            self.diagnosticsEditRevision = diagnosticsEditRevision
            self.diagnosticsContentRevision = diagnosticsContentRevision
            self.explicitDiagnosticsChoice = explicitDiagnosticsChoice
            self.customDiagnostics = customDiagnostics
            self.notes = notes
            self.textEditRevision = textEditRevision
            self.alternateSnapshot = alternateSnapshot
            self.additionalAlternates = additionalAlternates
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            stateVersion = try c.decodeIfPresent(UUID.self, forKey: .stateVersion)
            activeSnapshotID = try c.decodeIfPresent(UUID.self, forKey: .activeSnapshotID)
            sampleSlot = try c.decode(MaterialSlot.self, forKey: .sampleSlot)
            documentSlot = try c.decodeIfPresent(MaterialSlot.self, forKey: .documentSlot)
            previousDocumentSlot = try c.decodeIfPresent(MaterialSlot.self, forKey: .previousDocumentSlot)
            activeModeIndex = try c.decode(Int.self, forKey: .activeModeIndex)
            includeDiagnostics = try c.decode(Bool.self, forKey: .includeDiagnostics)
            diagnosticsEditRevision = try c.decode(UInt64.self, forKey: .diagnosticsEditRevision)
            diagnosticsContentRevision = try c.decode(UInt64.self, forKey: .diagnosticsContentRevision)
            explicitDiagnosticsChoice = try c.decode(Bool.self, forKey: .explicitDiagnosticsChoice)
            customDiagnostics = try c.decodeIfPresent(String.self, forKey: .customDiagnostics)
            notes = try c.decode(String.self, forKey: .notes)
            textEditRevision = try c.decode(UInt64.self, forKey: .textEditRevision)
            alternateSnapshot = try c.decodeIfPresent(RetainedConflictSnapshot.self, forKey: .alternateSnapshot)
            additionalAlternates = try c.decodeIfPresent([RetainedConflictSnapshot].self, forKey: .additionalAlternates) ?? []
        }

        var allAlternates: [RetainedConflictSnapshot] {
            var out: [RetainedConflictSnapshot] = []
            if let alternateSnapshot { out.append(alternateSnapshot) }
            out.append(contentsOf: additionalAlternates)
            return out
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
                customDiagnostics: customDiagnostics,
                notes: notes,
                textEditRevision: textEditRevision
            )
        }

        /// Returns the primary snapshot PLUS every retained alternate snapshot without dropping
        /// distinct content that happens to share an older snapshot ID (H16-03, H17-01).
        func allDistinctSnapshots() -> [RetainedConflictSnapshot] {
            var list: [RetainedConflictSnapshot] = [asConflictSnapshot()]
            for var alt in allAlternates {
                if list.contains(where: { $0.matchesContent(of: alt) }) { continue }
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
    }

    private enum SpillWriteOutcome {
        case succeeded(URL)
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
        case unreadable
        case conflict(diskCount: Int, hasUnsavedLocalEdit: Bool)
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
        let pref = languagePreference ?? ErrorFeedback.preferenceProvider().uiLanguage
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
        case restored(PreservedMaterialState, fileURL: URL)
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
    private static var busyOperationTimeout: TimeInterval { max(0.02, busyOperationTimeoutForTesting ?? 10.0) }
    /// Serialized background worker owning spill I/O; rotates to a fresh serial worker (bounded to
    /// at most 4 abandoned workers) if an underlying filesystem call stalls past deadline (H15-16, H22-41).
    private static let spillQueueLock = NSLock()
    private static var activeSpillIOQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackMaterialSpillIO", qos: .userInitiated)
    private static var abandonedSpillWorkerCount = 0
    private static let maxAbandonedSpillWorkers = 4
    /// Serializes per-incident spill commit ownership across rotated queues so a timed-out or
    /// superseded worker can never publish, overwrite, or delete sibling versions (H23-01).
    private static let spillCommitLock = NSLock()
    private static var activeSpillCommitOwnerByIncident: [UUID: UUID] = [:]

    private static func beginSpillCommitOwnership(for id: UUID) -> UUID {
        let owner = UUID()
        spillCommitLock.lock()
        activeSpillCommitOwnerByIncident[id] = owner
        spillCommitLock.unlock()
        return owner
    }

    private static func invalidateSpillCommitOwnership(for id: UUID, expectedOwner: UUID? = nil) {
        spillCommitLock.lock()
        if expectedOwner == nil || activeSpillCommitOwnerByIncident[id] == expectedOwner {
            activeSpillCommitOwnerByIncident.removeValue(forKey: id)
        }
        spillCommitLock.unlock()
    }

    private static func isSpillCommitOwner(_ owner: UUID, for id: UUID) -> Bool {
        spillCommitLock.lock()
        let matches = (activeSpillCommitOwnerByIncident[id] == owner)
        spillCommitLock.unlock()
        return matches
    }

    private static var spillIOQueue: DispatchQueue {
        spillQueueLock.lock(); defer { spillQueueLock.unlock() }
        return activeSpillIOQueue
    }
    private static func rotateSpillIOQueueAfterTimeout() {
        spillQueueLock.lock()
        defer { spillQueueLock.unlock() }
        guard abandonedSpillWorkerCount < maxAbandonedSpillWorkers else { return }
        abandonedSpillWorkerCount += 1
        activeSpillIOQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackMaterialSpillIO.\(abandonedSpillWorkerCount)", qos: .userInitiated)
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
    /// Tracks unresolved failed/dirty spill saves per incident UUID so a later successful spill
    /// for incident B can NEVER hide an earlier unsaved revision for incident A on quit (H18-07).
    private static var unresolvedFailedSpillByIncident: [UUID: UInt64] = [:]
    /// Tracks failed disk cleanup jobs for already-evicted/discarded incidents separately from
    /// unsaved edit spill failures so dismissing a cleanup-only banner does not strand quit warnings
    /// while unrelated dirty spills still block a clean quit (H22-43).
    private static var unresolvedCleanupFailuresByIncident: [UUID: UInt64] = [:]
    private static var spillBatchOutcomes: [UInt64: Bool] = [:]
    private static var activeSpillSaveTokens: [UUID: (batchID: UInt64, incidentID: UUID, isCleanupOnly: Bool)] = [:]
    private static var activeSpillSaveHadFailureOrDirtyEdit = false
    private static var spillSaveTerminationWaiters: [(id: UUID, batchID: UInt64?, timer: DispatchSourceTimer, completion: (Bool) -> Void)] = []
    /// Optional test overrides for spill I/O, close-confirmation alert, and plain-text save (H12-13, H13-01, H13-11..H13-13, H15-14, H15-16, H17-18, H17-34, H17-48, H18-05).
    static var spillDirectoryForTesting: URL?
    static var spillFileReaderForTesting: ((URL) throws -> Data)?
    static var spillFileWriterForTesting: ((Data, URL) throws -> Void)?
    static var spillFileRemoverForTesting: ((URL) throws -> Void)?
    static var spillDirectoryEnumeratorForTesting: ((URL) throws -> [(url: URL, mtime: Date, size: Int)])?
    static var resourceBudgetProbeForTesting: (() -> Bool)?
    static var confirmOversizedCloseAlertForTesting: ((FeedbackMaterialWindow) -> OversizedCloseChoice)?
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
    static var lastOversizedCloseDiagnosedSizeLimitForTesting = false
    static var lastOversizedCloseIncidentForTesting: ErrorIncident?
    enum OversizedCloseChoice { case keepOpen, saveZIP, savePlainText, reportProblem, discardAndClose }
    enum SpillRestoreConflictChoice { case keepBoth, useRestored, keepCurrent }

    /// True when ANY materials window has an active asynchronous spill save in flight, an open
    /// window awaiting an initial/retry spill probe, or an unresolved failed/dirty spill or
    /// unacknowledged cleanup failure for ANY incident pending recovery (H16-16, H17-04, H18-07, H21-04, H22-43).
    static var hasPendingSpillSaves: Bool {
        !activeSpillSaveTokens.isEmpty
            || retained.values.contains(where: { $0.isSpillSaveInFlight || !$0.hasCompletedInitialSpillProbe || $0.isSpillRestoreInFlight })
            || !unresolvedFailedSpillByIncident.isEmpty
            || !unresolvedCleanupFailuresByIncident.isEmpty
    }

    static var hasOpenWindowsWithPendingSpillProbe: Bool {
        retained.values.contains(where: { !$0.isClosed && (!$0.hasCompletedInitialSpillProbe || $0.isSpillRestoreInFlight) })
    }

    static var hasUnresolvedSpillFailures: Bool {
        !unresolvedFailedSpillByIncident.isEmpty || !unresolvedCleanupFailuresByIncident.isEmpty
    }

    /// Acknowledges dismissal of a cleanup-only failure for an already-evicted draft without
    /// claiming disk removal succeeded and without touching any unrelated dirty spill failures (H22-43).
    static func acknowledgeCleanupFailureDismissed(for incidentID: UUID) {
        unresolvedCleanupFailuresByIncident.removeValue(forKey: incidentID)
    }

    /// Starts tracked asynchronous spill saves for any open materials windows whose in-memory
    /// content exceeds the RAM preservation budget or has dirty edits newer than its adopted
    /// backing spill file on disk — AND registers bounded termination wait tokens for any open
    /// window whose initial/retry spill probe is still in flight so Quit never drops in-RAM edits
    /// while disk drafts are being listed (H20-03, H21-04).
    @discardableResult
    static func beginSpillSavesForOpenWindowsOnTermination() -> UInt64? {
        for window in Array(retained.values) {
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
    /// immediately usable while retaining dirty state and fencing late disk writes (H23-01, H23-19).
    static func thawAfterCancelledTermination() {
        var rotatedQueue = false
        for window in Array(retained.values) where !window.isClosed {
            let id = window.draft.incident.id
            if window.isSpillSaveInFlight {
                window.activeSpillSaveWatchdog?.cancel()
                window.activeSpillSaveWatchdog = nil
                if let owner = window.activeSpillCommitOwner {
                    invalidateSpillCommitOwnership(for: id, expectedOwner: owner)
                    window.activeSpillCommitOwner = nil
                } else {
                    invalidateSpillCommitOwnership(for: id)
                }
                window.spillSaveOperationToken &+= 1
                window.isSpillSaveInFlight = false
                window.hadSpillSaveFailureBeforeManualRescue = true
                if let token = window.activeTrackedSpillSaveToken {
                    window.activeTrackedSpillSaveToken = nil
                    finishTrackedSpillSave(token, incidentID: id, durableForLatestRevision: false)
                } else {
                    unresolvedFailedSpillByIncident[id] = currentSpillSaveBatchID
                }
                if !rotatedQueue {
                    rotateSpillIOQueueAfterTimeout()
                    rotatedQueue = true
                }
                window.setStatus(.key("Automatic local storage failed. Save a manual copy, keep this window open, or discard these edits.", tone: .warning))
                window.updateActionAvailability()
            }
            if !window.terminationProbeWaitTokens.isEmpty {
                let tokens = window.terminationProbeWaitTokens
                window.terminationProbeWaitTokens.removeAll()
                for token in tokens {
                    finishTrackedSpillSave(token, incidentID: id, durableForLatestRevision: false)
                }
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
        let maxDirty = unresolvedFailedSpillByIncident.values.max()
        let maxCleanup = unresolvedCleanupFailuresByIncident.values.max()
        switch (maxDirty, maxCleanup) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    private static func beginTrackedSpillSave(for incidentID: UUID, isCleanupOnly: Bool = false) -> UUID {
        let token = UUID()
        if activeSpillSaveTokens.isEmpty {
            currentSpillSaveBatchID &+= 1
            activeSpillSaveBatchID = currentSpillSaveBatchID
            activeSpillSaveHadFailureOrDirtyEdit = false
        }
        let batchID = activeSpillSaveBatchID ?? currentSpillSaveBatchID
        activeSpillSaveTokens[token] = (batchID: batchID, incidentID: incidentID, isCleanupOnly: isCleanupOnly)
        return token
    }

    private static func finishTrackedSpillSave(_ token: UUID, incidentID: UUID, durableForLatestRevision: Bool) {
        let removed = activeSpillSaveTokens.removeValue(forKey: token)
        let finishedBatchID = removed?.batchID ?? activeSpillSaveBatchID
        let resolvedIncidentID = removed?.incidentID ?? incidentID
        let isCleanupOnly = removed?.isCleanupOnly ?? false
        if !durableForLatestRevision {
            activeSpillSaveHadFailureOrDirtyEdit = true
            if isCleanupOnly {
                unresolvedCleanupFailuresByIncident[resolvedIncidentID] = finishedBatchID ?? currentSpillSaveBatchID
            } else {
                unresolvedFailedSpillByIncident[resolvedIncidentID] = finishedBatchID ?? currentSpillSaveBatchID
            }
        } else {
            // Clear ONLY this incident's failure marker; never erase another incident's unresolved dirty revision (H18-07, H22-43).
            if isCleanupOnly {
                unresolvedCleanupFailuresByIncident.removeValue(forKey: resolvedIncidentID)
            } else {
                unresolvedFailedSpillByIncident.removeValue(forKey: resolvedIncidentID)
            }
        }
        guard activeSpillSaveTokens.isEmpty else { return }
        let batchOK = !activeSpillSaveHadFailureOrDirtyEdit
        activeSpillSaveHadFailureOrDirtyEdit = false
        activeSpillSaveBatchID = nil
        if let batchID = finishedBatchID {
            spillBatchOutcomes[batchID] = batchOK
            if spillBatchOutcomes.count > 64, let oldestKey = spillBatchOutcomes.keys.min() {
                spillBatchOutcomes.removeValue(forKey: oldestKey)
            }
        }
        let overallOK = batchOK && unresolvedFailedSpillByIncident.isEmpty && unresolvedCleanupFailuresByIncident.isEmpty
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
                let overallOK = batchOK && unresolvedFailedSpillByIncident.isEmpty && unresolvedCleanupFailuresByIncident.isEmpty
                DispatchQueue.main.async { completion(overallOK) }
                return
            }
            if let batchID,
               let settledOK = spillBatchOutcomes[batchID],
               activeSpillSaveBatchID != batchID {
                let overallOK = settledOK && unresolvedFailedSpillByIncident.isEmpty && unresolvedCleanupFailuresByIncident.isEmpty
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

    struct MaterialExportSupplement {
        let markdown: String?
        let capturedMaterialEditRevision: UInt64
        let selectedResourceNames: [String]
        let hasDistinctAlternateDiagnostics: Bool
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

    static func readMaterialExportSupplementAsync(
        for incidentID: UUID,
        parentNotes: String? = nil,
        parentIncludeDiagnostics: Bool? = nil,
        parentDiagnostics: String? = nil,
        completion: @escaping (Result<MaterialExportSupplement, Error>) -> Void
    ) {
        let capturedMaterialRev = currentMaterialEditRevision(for: incidentID)
        let normalizedParentNotes = parentNotes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let allowDiagnosticsCheck = (parentIncludeDiagnostics != false)
        func buildSupplement(from states: [PreservedMaterialState]) -> MaterialExportSupplement {
            var sections: [String] = []
            // H22-37: Deduplicate by exact UTF-8 byte digest so canonically equivalent NFC/NFD
            // variants are never collapsed by Swift's `Set<String>` equality.
            var seenBodies: Set<String> = []
            var seenNotes: Set<String> = []
            if !normalizedParentNotes.isEmpty {
                seenNotes.insert(Self.textCoverageSignature(normalizedParentNotes))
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
            func checkAlternateDiagnostics(includeDiag: Bool, customDiag: String?) {
                guard allowDiagnosticsCheck, includeDiag, let customDiag else { return }
                guard !customDiag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                let digest = Self.textCoverageSignature(customDiag)
                // H23-05: Compare against actual parent export diagnostic bytes even when empty
                // so a cleared included parent editor never hides unique alternate diagnostics.
                if let parentDiagnostics {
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
            func appendSlot(_ heading: String, _ slot: MaterialSlot?) {
                guard let slot else { return }
                recordResources(from: slot)
                let trimmed = slot.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                let key = Self.textCoverageSignature("\(heading)\u{0}\(slot.text)")
                guard seenBodies.insert(key).inserted else { return }
                let nameSuffix = slot.displayName.map { " (\($0))" } ?? ""
                sections.append("### \(heading)\(nameSuffix)\n\n\(slot.text)")
            }
            func appendUniqueNotes(_ heading: String, _ rawNotes: String) {
                let trimmed = rawNotes.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seenNotes.insert(Self.textCoverageSignature(trimmed)).inserted else { return }
                sections.append("### \(heading)\n\n\(rawNotes)")
            }
            for (idx, st) in states.enumerated() {
                let prefix = states.count > 1 ? "Version \(idx + 1) — " : ""
                appendSlot("\(prefix)Failed fragment", st.sampleSlot)
                appendSlot("\(prefix)Complete document", st.documentSlot)
                appendSlot("\(prefix)Previous document", st.previousDocumentSlot)
                appendUniqueNotes("\(prefix)Notes", st.notes)
                checkAlternateDiagnostics(includeDiag: st.includeDiagnostics, customDiag: st.customDiagnostics)
                for (altIdx, alt) in st.allAlternates.enumerated() {
                    let altPrefix = "\(prefix)Saved Draft \(altIdx + 1) — "
                    appendSlot("\(altPrefix)Failed fragment", alt.sampleSlot)
                    appendSlot("\(altPrefix)Complete document", alt.documentSlot)
                    appendSlot("\(altPrefix)Previous document", alt.previousDocumentSlot)
                    appendUniqueNotes("\(altPrefix)Notes", alt.notes)
                    checkAlternateDiagnostics(includeDiag: alt.includeDiagnostics, customDiag: alt.customDiagnostics)
                }
            }
            // Diagnostic exclusions are strictly preserved: never emit diagnostics sections here (H22-35).
            if !selectedNames.isEmpty {
                let listing = selectedNames.map { "- \($0)" }.joined(separator: "\n")
                sections.append("### Selected Local Resources (not bundled in text export)\n\n\(listing)")
            }
            let markdown = sections.isEmpty ? nil : ("\n\n## Reproduction Materials\n\n" + sections.joined(separator: "\n\n"))
            return MaterialExportSupplement(
                markdown: markdown,
                capturedMaterialEditRevision: capturedMaterialRev,
                selectedResourceNames: selectedNames,
                hasDistinctAlternateDiagnostics: hasDistinctAlternateDiag
            )
        }

        var inMemoryStates: [PreservedMaterialState] = []
        if let open = retained[incidentID] {
            // H19-05: Treat the live open material editor as authoritative over its own RAM
            // backing snapshot (which `init` already hydrated including any retained alternates)
            // so deleted/redacted text is never reintroduced on export.
            if open.hasUserEditedLocalMaterials {
                inMemoryStates.append(open.currentPreservedStateSnapshot())
            }
        } else if let preserved = preservedStates[incidentID] ?? spillingEvictedStates[incidentID] {
            inMemoryStates.append(preserved)
        }
        let mightHaveDiskSpills = incidentsWithSpillFiles.contains(incidentID) || hasProtectedSpill(for: incidentID)
        if !mightHaveDiskSpills {
            completion(.success(buildSupplement(from: inMemoryStates)))
            return
        }
        let adoptedSlotVersions = retained[incidentID] != nil ? (activeEditorAdoptedSlotVersions[incidentID] ?? [:]) : [:]
        let dir = spillDirectory
        let maxTotal = maxSpillTotalBytes
        let reader = spillFileReaderForTesting
        let enumerator = spillDirectoryEnumeratorForTesting
        spillIOQueue.async {
            do {
                let urls = try Self.listIncidentSpillURLsOnWorker(for: incidentID, in: dir, enumerator: enumerator)
                var diskStates: [PreservedMaterialState] = []
                for url in urls {
                    // H19-04: Use the bounded spill loader so absent optional slots (e.g. a
                    // non-existent secondary `.new-draft.json`) are skipped cleanly while real
                    // read/size/decode errors still abort export cleanly.
                    switch Self.loadSpillStateOnWorker(at: url, maxTotalBytes: maxTotal, reader: reader) {
                    case .absent:
                        continue
                    case .restored(let decoded, _):
                        if let adoptedVersion = adoptedSlotVersions[url.lastPathComponent],
                           decoded.stateVersion == adoptedVersion {
                            continue
                        }
                        diskStates.append(decoded)
                    case .unreadable(let err, _):
                        throw err
                    }
                }
                let combined = inMemoryStates + diskStates
                DispatchQueue.main.async {
                    completion(.success(buildSupplement(from: combined)))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    /// True when the incident has user-edited open, RAM-archived, mid-eviction, or disk-spilled
    /// reproduction materials so `New Report` and `Restore Previous Draft` preserve its incident UUID (H16-04, H17-06).
    static func hasUserEditedMaterials(for incidentID: UUID) -> Bool {
        if let open = retained[incidentID], open.hasUserEditedLocalMaterials {
            return true
        }
        if let archived = preservedStates[incidentID] ?? spillingEvictedStates[incidentID] {
            if !archived.sampleSlot.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

    /// Coordinated parent `Discard Draft` cleanup: captures the complete live open editor state
    /// BEFORE closing without any untracked preliminary file delete, snapshots disk files before
    /// removal so a partial removal failure preserves EVERY live edit and pre-existing version,
    /// tracks cleanup separately from dirty spill saves, and removes ONLY `incidentID`'s files (H16-18, H17-15, H19-08, H21-16, H22-34, H22-43).
    static func discardArchivedMaterials(for incidentID: UUID, isEvictedCleanup: Bool = false, completion: @escaping (Bool, Error?) -> Void) {
        // H23-01: Fence any timed-out or in-flight spill worker for this incident BEFORE cleanup
        // starts so a late worker cannot recreate discarded files after removal.
        invalidateSpillCommitOwnership(for: incidentID)
        let previousProtection = spillProtectionByIncident[incidentID]
        let previousMemoryState = preservedStates[incidentID] ?? spillingEvictedStates[incidentID]
        let previousHadSpillFiles = incidentsWithSpillFiles.contains(incidentID)
        let previousSpillSummary = spillSummaryByIncident[incidentID]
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
            open.pendingCloseFingerprint = nil
            open.hasProtectedUnreadableSpill = false
            open.hasSpillConflict = false
            open.window?.close()
        }
        let baselineStateToRestore = capturedLiveEditorState ?? previousMemoryState
        spillProtectionByIncident.removeValue(forKey: incidentID)
        activeEditorAdoptedSlotVersions.removeValue(forKey: incidentID)
        preservedStates.removeValue(forKey: incidentID)
        spillingEvictedStates.removeValue(forKey: incidentID)
        preservedOrder.removeAll { $0 == incidentID }
        incidentsWithSpillFiles.remove(incidentID)
        spillSummaryByIncident.removeValue(forKey: incidentID)

        // Register pending deletion under the tracked spill/cleanup batch so Quit waits for
        // removal AND the caller's follow-up untrack handoff before replying `.terminateNow` (H19-08, H22-43).
        let cleanupToken = beginTrackedSpillSave(for: incidentID, isCleanupOnly: isEvictedCleanup)

        let dir = spillDirectory
        let maxTotal = maxSpillTotalBytes
        let reader = spillFileReaderForTesting
        let writer = spillFileWriterForTesting
        let remover = spillFileRemoverForTesting ?? { try FileManager.default.removeItem(at: $0) }
        let enumerator = spillDirectoryEnumeratorForTesting
        spillIOQueue.async {
            var firstError: Error? = nil
            let candidates: [URL]
            do {
                candidates = try Self.listIncidentSpillURLsOnWorker(for: incidentID, in: dir, enumerator: enumerator)
            } catch {
                // H17-15: Real directory listing failure must NEVER be reported as a complete discard
                // when versioned spill files may remain on disk!
                firstError = error
                candidates = []
            }
            // H22-34: Pre-load existing candidate files before removing so if a later delete fails
            // partway through, already-removed versions can be restored both on disk and in memory!
            var preloadedByURL: [(url: URL, rawData: Data?, decoded: PreservedMaterialState?)] = []
            if firstError == nil {
                for fileURL in candidates {
                    switch Self.loadSpillStateOnWorker(at: fileURL, maxTotalBytes: maxTotal, reader: reader) {
                    case .absent:
                        continue
                    case .restored(let decoded, _):
                        let raw = try? JSONEncoder().encode(decoded)
                        preloadedByURL.append((fileURL, raw, decoded))
                    case .unreadable:
                        preloadedByURL.append((fileURL, nil, nil))
                    }
                }
            }
            var removedEntries: [(url: URL, rawData: Data?, decoded: PreservedMaterialState?)] = []
            for entry in preloadedByURL {
                do {
                    try remover(entry.url)
                    removedEntries.append(entry)
                } catch {
                    if !isNoSuchFileError(error) && firstError == nil {
                        firstError = error
                    }
                }
            }
            // If removal failed partway through after deleting an earlier file, attempt to restore
            // every already-deleted file back to disk so disk versions remain intact too (H22-34).
            var recoveredDiskStates: [PreservedMaterialState] = []
            if firstError != nil {
                for removed in removedEntries {
                    if let decoded = removed.decoded {
                        recoveredDiskStates.append(decoded)
                    }
                    if let rawData = removed.rawData {
                        if let writer {
                            try? writer(rawData, removed.url)
                        } else {
                            try? PrivateFileWriter.writeAtomic(rawData, to: removed.url)
                        }
                    }
                }
            }
            DispatchQueue.main.async {
                if let firstError {
                    if previousHadSpillFiles || previousProtection != nil || !preloadedByURL.isEmpty {
                        incidentsWithSpillFiles.insert(incidentID)
                    }
                    if let previousSpillSummary {
                        spillSummaryByIncident[incidentID] = previousSpillSummary
                    }
                    if let previousProtection {
                        spillProtectionByIncident[incidentID] = previousProtection
                    }
                    // Restore live editor state merged with any pre-existing versions whose disk
                    // files were removed before the partial cleanup failure (H22-34).
                    var restoredState = baselineStateToRestore
                    for recovered in recoveredDiskStates {
                        if var base = restoredState {
                            var allSnaps = base.allDistinctSnapshots()
                            for snap in recovered.allDistinctSnapshots() {
                                if !allSnaps.contains(where: { $0.matchesContent(of: snap) }) {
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
                    completion(false, firstError)
                    finishTrackedSpillSave(cleanupToken, incidentID: incidentID, durableForLatestRevision: false)
                } else {
                    bumpMaterialEditRevision(for: incidentID)
                    unresolvedFailedSpillByIncident.removeValue(forKey: incidentID)
                    unresolvedCleanupFailuresByIncident.removeValue(forKey: incidentID)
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
        protectedIncidentFilenames: Set<String>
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

        var backedVersionByFilename: [String: UUID] = [:]
        var backedVersionByIncidentPrefix: [String: UUID] = [:]
        for (incID, state) in preservedStates {
            guard let version = state.stateVersion else { continue }
            let primaryName = primarySpillFilename(for: incID)
            if !protectedFilenames.contains(primaryName) {
                backedVersionByFilename[primaryName] = version
            }
            backedVersionByIncidentPrefix[incID.uuidString] = version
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

    /// Transactionally encodes, picks an exclusive versioned destination slot (unless tight-quota
    /// replacement explicitly specifies `preferredTargetName`), validates per-incident commit
    /// ownership before publishing or deleting any version so a timed-out worker can never
    /// overwrite a newer save or recreate discarded files (H23-01), preserves uncertain inventory
    /// exclusively (H22-03), reclaims verified RAM-backed duplicates BEFORE touching disk (H22-33),
    /// and returns a typed outcome preserving exact I/O errors (H13-13, H14-01, H14-02, H15-06, H16-02, H16-17).
    private static func writeSpillStateOnWorker(
        _ state: PreservedMaterialState,
        for id: UUID,
        protectedIncidentFilenames: Set<String>,
        requireExclusiveFreshDestination: Bool = false,
        preferredTargetName: String? = nil,
        commitOwner: UUID? = nil,
        useExclusiveVersionedFilename: Bool = true,
        retireUnprotectedSiblingsOnCommit: Bool = false,
        dir: URL,
        maxEntryBytes: Int,
        maxTotalBytes: Int,
        redundancy: QuotaRedundancySnapshot,
        reader: ((URL) throws -> Data)?,
        writer: ((Data, URL) throws -> Void)?,
        remover: ((URL) throws -> Void)?,
        enumerator: ((URL) throws -> [(url: URL, mtime: Date, size: Int)])?
    ) -> SpillWriteOutcome {
        if let commitOwner, !Self.isSpillCommitOwner(commitOwner, for: id) {
            return .superseded
        }
        guard state.approximateByteSize <= maxEntryBytes else { return .entryTooLarge }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(state)
            guard data.count <= maxTotalBytes else { return .entryTooLarge }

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

            // H22-03: When the directory inventory was previously uncertain (earlier listing failed),
            // protect EVERY existing spill file belonging to this incident discovered now and pick a
            // brand-new unused versioned filename so no unseen secondary draft can ever be replaced!
            var effectiveProtected = redundancy.protectedFilenames.union(protectedIncidentFilenames)
            let existingNames = Set(entries.map { $0.url.lastPathComponent })
            if requireExclusiveFreshDestination {
                for name in existingNames where isSpillFilename(name, for: id) {
                    effectiveProtected.insert(name)
                }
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
            } else if let preferredTargetName, !effectiveProtected.contains(preferredTargetName) {
                targetName = preferredTargetName
                createdFreshExclusiveTarget = !existingNames.contains(preferredTargetName)
            } else if useExclusiveVersionedFilename {
                // H23-01: Write each save attempt to an exclusive fresh versioned filename so a
                // timed-out worker resuming late can never overwrite a newer successful save!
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

            // Capture this incident's own unprotected older spill files discovered BEFORE writing
            // so replacing them via an exclusive fresh filename neither double-counts them against
            // `maxTotalBytes` nor risks deleting any concurrent newer attempt's file (H23-01).
            let replaceableSameIncidentURLs: [URL]
            if retireUnprotectedSiblingsOnCommit && !requireExclusiveFreshDestination && preferredTargetName == nil {
                replaceableSameIncidentURLs = entries.compactMap { entry in
                    let name = entry.url.lastPathComponent
                    guard name != targetName,
                          isSpillFilename(name, for: id),
                          !effectiveProtected.contains(name) else { return nil }
                    return entry.url
                }
            } else {
                replaceableSameIncidentURLs = []
            }
            let replaceableSameIncidentNames = Set(replaceableSameIncidentURLs.map(\.lastPathComponent))

            let otherEntries = entries.filter {
                let name = $0.url.lastPathComponent
                return name != targetName && !replaceableSameIncidentNames.contains(name)
            }
            var soleCopyBytes = 0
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

            // Re-verify commit ownership BEFORE reclaiming quota or touching disk (H23-01).
            if let commitOwner, !Self.isSpillCommitOwner(commitOwner, for: id) {
                return .superseded
            }

            // H22-33: Reclaim verified RAM-backed duplicates BEFORE touching `target` so a failed
            // reclamation NEVER displaces or deletes the sole previously saved copy at `target`!
            let totalBeforeWrite = soleCopyBytes + disposableEntries.reduce(0) { $0 + $1.size } + data.count
            let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
            if totalBeforeWrite > maxTotalBytes {
                var remainingTotal = totalBeforeWrite
                for entry in disposableEntries.sorted(by: { $0.mtime < $1.mtime }) {
                    guard remainingTotal > maxTotalBytes else { break }
                    if let commitOwner, !Self.isSpillCommitOwner(commitOwner, for: id) {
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

            if let commitOwner, !Self.isSpillCommitOwner(commitOwner, for: id) {
                return .superseded
            }

            if let writer {
                try writer(data, target)
            } else if createdFreshExclusiveTarget {
                try PrivateFileWriter.writeAtomicWithExpectation(data, to: target, expectation: .mustNotExist)
            } else {
                try PrivateFileWriter.writeAtomic(data, to: target)
            }

            // H23-01: Verify ownership IMMEDIATELY after writing. If timed out, superseded, or
            // discarded while `writer` was blocked, immediately unlink ONLY the exclusive file
            // THIS worker created and NEVER touch any sibling files!
            if let commitOwner, !Self.isSpillCommitOwner(commitOwner, for: id) {
                if createdFreshExclusiveTarget {
                    try? effectiveRemover(target)
                }
                return .superseded
            }

            if !replaceableSameIncidentURLs.isEmpty {
                for oldURL in replaceableSameIncidentURLs {
                    if let commitOwner, !Self.isSpillCommitOwner(commitOwner, for: id) {
                        break
                    }
                    try? effectiveRemover(oldURL)
                }
            }
            return .succeeded(target)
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
        spillingEvictedStates.removeAll()
        preservedOrder.removeAll()
        spillProtectionByIncident.removeAll()
        activeEditorAdoptedSlotVersions.removeAll()
        incidentsWithSpillFiles.removeAll()
        spillSummaryByIncident.removeAll()
        materialEditRevisionByIncident.removeAll()
        activeSpillSaveTokens.removeAll()
        activeSpillSaveBatchID = nil
        unresolvedFailedSpillByIncident.removeAll()
        unresolvedCleanupFailuresByIncident.removeAll()
        spillBatchOutcomes.removeAll()
        activeSpillSaveHadFailureOrDirtyEdit = false
        for waiter in spillSaveTerminationWaiters { waiter.timer.cancel() }
        spillSaveTerminationWaiters.removeAll()
        busyOperationTimeoutForTesting = nil
        lastOversizedCloseDiagnosedSizeLimitForTesting = false
        lastOversizedCloseIncidentForTesting = nil
        spillQueueLock.lock()
        abandonedSpillWorkerCount = 0
        spillQueueLock.unlock()
        spillCommitLock.lock()
        activeSpillCommitOwnerByIncident.removeAll()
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
    /// Injectable destination & file writer hooks for plain-text Save As recovery (H13-12).
    var savePlainTextDestinationProviderForTesting: (() -> URL?)?
    var plainTextFileWriterForTesting: ((String, URL) throws -> Void)?
    /// Injectable hook observing detached confirmed ZIP save failures after window closure (H14-13).
    var detachedZIPSaveFailurePresenterForTesting: ((ErrorIncident, URL, Error, @escaping () -> Void) -> Void)?
    /// Injectable hook invoked immediately after DestinationPublicationQueue releases a ZIP write
    /// and before main-thread completion delivery so tests can deterministically exercise post-release
    /// destination replacement races (H23-04).
    var afterZIPPublicationReleaseForTesting: ((URL) -> Void)?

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
    /// Backing spill snapshot adopted on open and kept intact on disk until a replacement write
    /// succeeds durably or the user explicitly discards the draft (H20-03).
    private var adoptedBackingSpillOnDisk: (filename: String, state: PreservedMaterialState)?
    private struct DurableManualSaveEntry {
        let destinationKey: String
        let destinationURL: URL
        let contentDigest: String
        let fileRevision: BoundedFileReader.FileRevisionSnapshot?
        let archiveDigestSHA256: String?
        let requiresDiskSurvivalCheck: Bool
    }

    /// Destination-bound manual save tracking so saving slot B to the same path as slot A
    /// invalidates A's coverage and quit verifies distinct surviving files off-main (H22-01, H23-04).
    private var durablySavedByDestination: [String: DurableManualSaveEntry] = [:]
    private var hadSpillSaveFailureBeforeManualRescue = false
    private var hasUncertainSpillInventory = false
    private var pendingCloseFingerprint: PersistedEditFingerprint?
    private var spillSaveOperationToken: UInt64 = 0
    private var activeTrackedSpillSaveToken: UUID?
    private var activeSpillCommitOwner: UUID?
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
    private(set) var packageURL: URL?
    private var packageDigestSHA256: String?
    private var packageSelectionRevision: UInt64 = 0
    private var activeSnapshotID = UUID()
    private var sampleSlot: MaterialSlot
    private var documentSlot: MaterialSlot?
    private var previousDocumentSlot: MaterialSlot?
    private var retainedAlternates: [RetainedConflictSnapshot] = []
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
    var hasAlternateSnapshotForTesting: Bool { !retainedAlternates.isEmpty }
    var hasCompletedInitialSpillProbeForTesting: Bool { hasCompletedInitialSpillProbe }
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
    var spillRecoveryLabelTextForTesting: String { spillRecoveryLabel.stringValue }
    func setSourceTextForTesting(_ text: String) {
        source.string = text
        commitCurrentEditorText()
        activeSnapshotID = UUID()
        hasUserEditedLocalMaterials = true
        resourceSelectionRevision &+= 1
    }
    func recordOperationFailureForTesting(_ incident: ErrorIncident) {
        recordOperationFailure(incident)
    }
    static func registerRetainedForTesting(_ controller: FeedbackMaterialWindow) {
        retained[controller.draft.incident.id] = controller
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
    static var retainedCountForTesting: Int { retained.count }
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
        incidentsWithSpillFiles.removeAll()
        spillSummaryByIncident.removeAll()
        activeSpillSaveTokens.removeAll()
        activeSpillSaveBatchID = nil
        unresolvedFailedSpillByIncident.removeAll()
        spillBatchOutcomes.removeAll()
        activeSpillSaveHadFailureOrDirtyEdit = false
        for waiter in spillSaveTerminationWaiters { waiter.timer.cancel() }
        spillSaveTerminationWaiters.removeAll()
        lastOversizedCloseDiagnosedSizeLimitForTesting = false
        lastOversizedCloseIncidentForTesting = nil
        chooseSpillRestoreVersionForTesting = nil
        reviewPackageAlertPresenterForTesting = nil
        spillCommitLock.lock()
        activeSpillCommitOwnerByIncident.removeAll()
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
        refreshSpillRecoveryBannerText()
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

    private func currentPersistedEditFingerprint() -> PersistedEditFingerprint {
        PersistedEditFingerprint(
            resourceSelectionRevision: resourceSelectionRevision,
            includeDiagnostics: draft.includeDiagnostics,
            diagnosticsEditRevision: draft.diagnosticsEditRevision,
            diagnosticsContentRevision: draft.diagnosticsContentRevision,
            textEditRevision: draft.textEditRevision
        )
    }

    private func currentPreservedStateSnapshot(version: UUID = UUID()) -> PreservedMaterialState {
        commitCurrentEditorText()
        return PreservedMaterialState(
            stateVersion: version,
            activeSnapshotID: activeSnapshotID,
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
            alternateSnapshot: retainedAlternates.first,
            additionalAlternates: Array(retainedAlternates.dropFirst())
        )
    }

    private static func storePreservedStateInMemory(_ state: PreservedMaterialState, for id: UUID) {
        let incomingBytes = state.approximateByteSize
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
            Self.incidentsWithSpillFiles.insert(evictedID)
            let commitOwner = Self.beginSpillCommitOwnership(for: evictedID)
            let saveToken = Self.beginTrackedSpillSave(for: evictedID)
            Self.spillIOQueue.async {
                let outcome = Self.writeSpillStateOnWorker(
                    evictedState,
                    for: evictedID,
                    protectedIncidentFilenames: protectedForEvicted,
                    requireExclusiveFreshDestination: requireExclusiveForEvicted,
                    commitOwner: commitOwner,
                    useExclusiveVersionedFilename: true,
                    retireUnprotectedSiblingsOnCommit: protectedForEvicted.isEmpty && !requireExclusiveForEvicted,
                    dir: dir,
                    maxEntryBytes: maxEntry,
                    maxTotalBytes: maxTotal,
                    redundancy: redundancy,
                    reader: reader,
                    writer: writer,
                    remover: remover,
                    enumerator: enumerator
                )
                let wrote: Bool
                if case .succeeded = outcome {
                    wrote = true
                } else {
                    wrote = false
                }
                DispatchQueue.main.async {
                    let stillSameInFlight = (Self.spillingEvictedStates[evictedID]?.stateVersion == evictedState.stateVersion)
                    if stillSameInFlight {
                        Self.spillingEvictedStates.removeValue(forKey: evictedID)
                    }
                    if wrote {
                        Self.incidentsWithSpillFiles.insert(evictedID)
                        Self.recordSpillSummary(
                            Self.spillSummary(for: evictedState),
                            for: evictedID,
                            mergeWithExisting: !protectedForEvicted.isEmpty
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
        }
    }

    private static func scheduleRemoveUnprotectedSpillFilesAsync(for id: UUID, keeping keepFilenames: Set<String> = [], dir: URL) {
        let remover = Self.spillFileRemoverForTesting ?? { try FileManager.default.removeItem(at: $0) }
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        Self.spillIOQueue.async {
            let urls = Self.incidentSpillURLsOnWorker(for: id, in: dir, enumerator: enumerator)
            // H22-02: Before deleting any unprotected spill during `.discardUnsavedOnly`, verify
            // at least one kept backing file actually exists on disk so we never orphan/wipe the
            // sole merged copy!
            if !keepFilenames.isEmpty {
                let keptExists = keepFilenames.contains { keptName in
                    let candidate = dir.appendingPathComponent(keptName)
                    if let enumerator, let listed = try? enumerator(dir) {
                        if listed.contains(where: { $0.url.lastPathComponent == keptName }) {
                            return true
                        }
                    }
                    var st = stat()
                    return candidate.withUnsafeFileSystemRepresentation { p in
                        guard let p else { return false }
                        return lstat(p, &st) == 0
                    }
                }
                guard keptExists else { return }
            }
            for url in urls {
                if keepFilenames.contains(url.lastPathComponent) { continue }
                try? remover(url)
            }
        }
    }

    /// Enforces the 24 MiB in-memory archive ceiling BEFORE inserting so a single oversized closed
    /// window (>24 MiB) never exceeds the byte budget OR evicts earlier recoverable drafts (H12-13).
    /// Unexamined disk spill slots (close before initial probe settles) and protected unreadable or
    /// conflicting disk spills are NEVER deleted or overwritten (H13-01, H14-01, H15-04, H15-05, H16-01, H16-02).
    private func preserveSlotsAsyncOnClose() {
        let id = draft.incident.id
        // H16-01: Never delete or overwrite unexamined disk slots if close arrived before the initial
        // spill probe returned to the main queue. If the user made small local edits before a programmatic
        // close bypassed `windowShouldClose`, retain them in RAM without touching any disk spill files so
        // the next open reconciles both safely.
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
        let incomingBytes = state.approximateByteSize
        var extraProtected: Set<String> = []
        if hasProtectedUnreadableSpill || hasSpillConflict {
            extraProtected.insert(Self.primarySpillFilename(for: id))
        }
        let protectedForIncident = Self.protectedFilenames(for: id, extraProtected: extraProtected)
        let dir = Self.spillDirectory
        if incomingBytes > Self.maxPreservedByteBudget {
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
            let commitOwner = Self.beginSpillCommitOwnership(for: id)
            let saveToken = Self.beginTrackedSpillSave(for: id)
            Self.spillIOQueue.async {
                let outcome = Self.writeSpillStateOnWorker(
                    state,
                    for: id,
                    protectedIncidentFilenames: protectedForIncident,
                    commitOwner: commitOwner,
                    useExclusiveVersionedFilename: true,
                    retireUnprotectedSiblingsOnCommit: protectedForIncident.isEmpty,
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
                if case .succeeded = outcome {
                    wrote = true
                }
                DispatchQueue.main.async {
                    if wrote && Self.isSpillCommitOwner(commitOwner, for: id) {
                        Self.incidentsWithSpillFiles.insert(id)
                        Self.recordSpillSummary(
                            Self.spillSummary(for: state),
                            for: id,
                            mergeWithExisting: !protectedForIncident.isEmpty
                        )
                    }
                    Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: wrote)
                }
            }
            return
        }
        Self.storePreservedStateInMemory(state, for: id)
        if protectedForIncident.isEmpty {
            Self.incidentsWithSpillFiles.remove(id)
            Self.spillSummaryByIncident.removeValue(forKey: id)
            Self.scheduleRemoveUnprotectedSpillFilesAsync(for: id, dir: dir)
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
        let restoredFromMemory = Self.preservedStates[id] ?? Self.spillingEvictedStates[id]
        if let preserved = restoredFromMemory {
            self.activeSnapshotID = preserved.activeSnapshotID ?? preserved.stateVersion ?? UUID()
            self.sampleSlot = preserved.sampleSlot
            self.documentSlot = preserved.documentSlot
            self.previousDocumentSlot = preserved.previousDocumentSlot
            self.retainedAlternates = preserved.allAlternates
            self.activeModeIndex = preserved.activeModeIndex
            self.hasUserEditedLocalMaterials = true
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
                draft.restoreNotes(preserved.notes)
                draft.textEditRevision = preserved.textEditRevision
            }
        } else {
            self.sampleSlot = MaterialSlot(
                text: draft.materialContext?.sample ?? "",
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "sample.md",
                resources: [],
                sourceFormat: .markdown,
                windowScope: .full,
                startLineOffset: 0,
                startLineUnknown: false
            )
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
        let key = "Could not restore previously saved oversized edits. Retry restoring them or discard them to start fresh."
        spillRecoveryMessageKey = key
        spillConflictBannerState = .unreadable
        refreshSpillRecoveryBannerText()
        syncSpillRecoveryVisibility()
    }

    private func refreshSpillRecoveryBannerText() {
        switch spillConflictBannerState {
        case .unreadable:
            spillRecoveryLabel.stringValue = ErrorFeedback.text("Could not restore previously saved oversized edits. Retry restoring them or discard them to start fresh.")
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
        case nil:
            if let msgKey = spillRecoveryMessageKey {
                spillRecoveryLabel.stringValue = ErrorFeedback.text(msgKey)
            }
        }
    }

    private func presentConflictSpillRecovery(diskCount: Int, hasUnsavedLocalEdit: Bool) {
        spillRecoveryMessageKey = nil
        spillConflictBannerState = .conflict(diskCount: diskCount, hasUnsavedLocalEdit: hasUnsavedLocalEdit)
        refreshSpillRecoveryBannerText()
        syncSpillRecoveryVisibility()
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
        if currentStatusKind == .preparingDocument {
            setStatus(.none)
        }
    }

    private func adoptLoadedSpillState(_ preserved: PreservedMaterialState) {
        activeSnapshotID = preserved.activeSnapshotID ?? preserved.stateVersion ?? UUID()
        sampleSlot = preserved.sampleSlot
        documentSlot = preserved.documentSlot
        previousDocumentSlot = preserved.previousDocumentSlot
        retainedAlternates = preserved.allAlternates
        activeModeIndex = preserved.activeModeIndex
        hasUserEditedLocalMaterials = true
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
            draft.restoreNotes(preserved.notes)
            draft.textEditRevision = preserved.textEditRevision
        }
        mode.selectItem(at: activeModeIndex)
        include.state = draft.includeDiagnostics ? .on : .off
        source.string = activeSlot?.text ?? ""
        // Advance revision and invalidate any in-flight or displayed ZIP on adoption so an older
        // initial-sample archive can never stay associated with newly restored text (H16-14).
        resourceSelectionRevision &+= 1
        invalidatePendingZIP(clearStatusMessage: false)
        updateFiles()
        updateActionAvailability()
    }

    private func startAsyncSpillProbe(initialHadMemoryState: Bool) {
        let id = draft.incident.id
        let dir = Self.spillDirectory
        let maxTotal = Self.maxSpillTotalBytes
        let reader = Self.spillFileReaderForTesting
        let remover = Self.spillFileRemoverForTesting
        let enumerator = Self.spillDirectoryEnumeratorForTesting
        spillRestoreToken &+= 1
        let capturedToken = spillRestoreToken
        // H22-44: Capture FULL persisted edit fingerprint (including `includeDiagnostics` and
        // live-parent metadata revisions, not just `resourceSelectionRevision`) at probe start.
        let fingerprintAtProbeStart = currentPersistedEditFingerprint()
        isSpillRestoreInFlight = true
        hasCompletedInitialSpillProbe = false
        updateActionAvailability()
        activeSpillProbeWatchdog?.cancel()
        let probeWatchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.spillRestoreToken == capturedToken, self.isSpillRestoreInFlight else { return }
            // H22-41: Fence stalled probe so the window remains recoverable & closable, rotate the
            // spill worker queue (bounded), and mark directory inventory uncertain!
            self.spillRestoreToken &+= 1
            self.isSpillRestoreInFlight = false
            self.hasCompletedInitialSpillProbe = true
            self.hasProtectedUnreadableSpill = true
            self.hasUncertainSpillInventory = true
            var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
            rec.hasUncertainDirectoryInventory = true
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            rec.lastError = timeoutErr
            Self.spillProtectionByIncident[id] = rec
            Self.incidentsWithSpillFiles.insert(id)
            Self.rotateSpillIOQueueAfterTimeout()
            self.presentUnreadableSpillRecovery(error: timeoutErr)
            self.cancelPendingCloseLeavingWindowOpen()
            self.updateActionAvailability()
            self.completeTerminationProbeWaitIfNeeded()
        }
        activeSpillProbeWatchdog = probeWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: probeWatchdog)

        Self.spillIOQueue.async { [weak self] in
            var restoredItems: [(state: PreservedMaterialState, url: URL)] = []
            var unreadableItems: [(error: Error, url: URL)] = []
            var directoryScanError: Error? = nil
            do {
                let candidateURLs = try Self.listIncidentSpillURLsOnWorker(for: id, in: dir, enumerator: enumerator)
                for fileURL in candidateURLs {
                    switch Self.loadSpillStateOnWorker(at: fileURL, maxTotalBytes: maxTotal, reader: reader) {
                    case .absent:
                        continue
                    case .restored(let st, let url):
                        restoredItems.append((st, url))
                    case .unreadable(let err, let url):
                        unreadableItems.append((err, url))
                    }
                }
            } catch {
                // H22-03: Represent a directory enumeration failure explicitly as uncertain
                // inventory instead of inventing a single unreadable primary filename.
                directoryScanError = error
            }
            DispatchQueue.main.async {
                guard let self, !self.isClosed, self.spillRestoreToken == capturedToken else { return }
                self.activeSpillProbeWatchdog?.cancel()
                self.activeSpillProbeWatchdog = nil
                self.isSpillRestoreInFlight = false
                self.hasCompletedInitialSpillProbe = true
                defer { self.completeTerminationProbeWaitIfNeeded() }
                let currentFP = self.currentPersistedEditFingerprint()
                let userEditedTextOrResourcesDuringProbe = currentFP.resourceSelectionRevision != fingerprintAtProbeStart.resourceSelectionRevision
                let userEditedMetadataDuringProbe = !userEditedTextOrResourcesDuringProbe && (currentFP != fingerprintAtProbeStart)
                let userEditedDuringProbe = userEditedTextOrResourcesDuringProbe || userEditedMetadataDuringProbe
                let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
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
                    protect(filenames: [], error: directoryScanError, uncertainInventory: true)
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    if initialHadMemoryState || userEditedDuringProbe {
                        self.resourceSelectionRevision &+= 1
                    }
                    self.presentUnreadableSpillRecovery(error: directoryScanError)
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
                    self.hasProtectedUnreadableSpill = false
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
                    Self.incidentsWithSpillFiles.remove(id)
                    Self.spillSummaryByIncident.removeValue(forKey: id)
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
                    if restoredItems.count == 1 && !initialHadMemoryState && !userEditedDuringProbe {
                        let single = restoredItems[0]
                        self.adoptLoadedSpillState(single.state)
                        if let v = single.state.stateVersion {
                            Self.activeEditorAdoptedSlotVersions[id, default: [:]][single.url.lastPathComponent] = v
                        }
                        // Keep the adopted readable spill intact on disk until replaced durably or explicitly discarded (H20-03).
                        self.adoptedBackingSpillOnDisk = (filename: single.url.lastPathComponent, state: single.state)
                        if hadDeferredClose {
                            protect(filenames: [single.url.lastPathComponent], error: nil)
                            self.protectedDiskSnapshotsOnOpen = [(single.url.lastPathComponent, single.state)]
                        }
                    } else if !restoredItems.isEmpty {
                        protect(filenames: Set(restoredItems.map { $0.url.lastPathComponent }), error: nil)
                        self.protectedDiskSnapshotsOnOpen = restoredItems.map { ($0.url.lastPathComponent, $0.state) }
                        self.hasSpillConflict = true
                        self.pendingPrimarySpillConflictState = restoredItems.first?.state
                        self.pendingSecondarySpillConflictState = restoredItems.dropFirst().first?.state
                    }
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    if initialHadMemoryState || userEditedDuringProbe || !restoredItems.isEmpty {
                        self.resourceSelectionRevision &+= 1
                    }
                    self.presentUnreadableSpillRecovery(error: unreadableItems.first?.error)
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.updateActionAvailability()
                    return
                }

                if restoredItems.count >= 2 {
                    // Multiple readable spill files exist: keep ALL files protected on disk and
                    // surface conflict resolution without dropping any draft (H15-05, H16-02, H16-03, H17-02).
                    protect(filenames: Set(restoredItems.map { $0.url.lastPathComponent }), error: nil)
                    self.protectedDiskSnapshotsOnOpen = restoredItems.map { ($0.url.lastPathComponent, $0.state) }
                    self.hasProtectedUnreadableSpill = false
                    self.hasSpillConflict = true
                    self.pendingPrimarySpillConflictState = restoredItems.first?.state
                    self.pendingSecondarySpillConflictState = restoredItems.last?.state
                    if !initialHadMemoryState && !userEditedDuringProbe {
                        self.adoptLoadedSpillState(restoredItems.last!.state)
                    }
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    self.resourceSelectionRevision &+= 1
                    self.presentConflictSpillRecovery(
                        diskCount: restoredItems.count,
                        hasUnsavedLocalEdit: initialHadMemoryState || userEditedDuringProbe
                    )
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.updateActionAvailability()
                    return
                }

                // Exactly 1 readable spill file and 0 unreadable files.
                let single = restoredItems[0]
                if initialHadMemoryState && !userEditedDuringProbe {
                    // If the disk file is an identical backup of the in-memory copy (e.g., reopened
                    // right after an eviction spill), adopt it without false conflict while keeping
                    // oversized backing copies durable on disk until replaced or discarded (H17-06, H20-03).
                    let currentSnap = self.currentPreservedStateSnapshot()
                    let samePrimary = single.state.asConflictSnapshot().matchesContent(of: currentSnap.asConflictSnapshot())
                    let sameAlternates = single.state.allAlternates.count == currentSnap.allAlternates.count
                        && zip(single.state.allAlternates, currentSnap.allAlternates).allSatisfy { $0.matchesContent(of: $1) }
                    if samePrimary && sameAlternates {
                        self.hasProtectedUnreadableSpill = false
                        self.hasSpillConflict = false
                        self.spillRecoveryMessageKey = nil
                        self.spillConflictBannerState = nil
                        self.protectedDiskSnapshotsOnOpen = []
                        Self.spillProtectionByIncident.removeValue(forKey: id)
                        if single.state.approximateByteSize > Self.maxPreservedByteBudget {
                            self.adoptedBackingSpillOnDisk = (filename: single.url.lastPathComponent, state: single.state)
                            if let v = single.state.stateVersion {
                                Self.activeEditorAdoptedSlotVersions[id, default: [:]][single.url.lastPathComponent] = v
                            }
                        } else {
                            self.adoptedBackingSpillOnDisk = nil
                            Self.spillIOQueue.async { try? effectiveRemover(single.url) }
                        }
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
                    self.pendingPrimarySpillConflictState = single.state
                    self.pendingSecondarySpillConflictState = nil
                    self.materialEditRevisionAtUnreadableLoad = self.resourceSelectionRevision
                    self.resourceSelectionRevision &+= 1
                    self.presentConflictSpillRecovery(diskCount: 1, hasUnsavedLocalEdit: true)
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.updateActionAvailability()
                    return
                }

                // Clean single-file adoption! Keep the durable disk copy intact until a replacement
                // spill is written durably or the user explicitly discards the draft (H20-03).
                // Note: `adoptLoadedSpillState` preserves any newer diagnostics opt-out/parent edit
                // made during the suspended probe (H22-44).
                self.adoptLoadedSpillState(single.state)
                if let v = single.state.stateVersion {
                    Self.activeEditorAdoptedSlotVersions[id, default: [:]][single.url.lastPathComponent] = v
                }
                self.adoptedBackingSpillOnDisk = (filename: single.url.lastPathComponent, state: single.state)
                Self.recordSpillSummary(Self.spillSummary(for: single.state), for: id, mergeWithExisting: false)
                self.hasProtectedUnreadableSpill = false
                self.hasSpillConflict = false
                self.spillRecoveryMessageKey = nil
                self.spillConflictBannerState = nil
                self.protectedDiskSnapshotsOnOpen = []
                Self.spillProtectionByIncident.removeValue(forKey: id)
                self.syncSpillRecoveryVisibility()
                self.updateActionAvailability()

                if hadDeferredClose, let deferredWindow, !self.isChoosingDocument, !self.isValidatingResources {
                    let adoptedCurrent = self.currentPreservedStateSnapshot()
                    if self.matchesBackingState(adoptedCurrent, backing: single.state) {
                        // H16-01, H22-44: Only take `.alreadyPreserved` when the FULL current state
                        // (including `includeDiagnostics`, custom diagnostics, and notes) matches the
                        // backing spill on disk!
                        self.pendingCloseAfterBusyOperation = false
                        self.pendingCloseWindow = nil
                        self.pendingCloseFingerprint = nil
                        self.setStatus(.none)
                        self.pendingCloseDisposition = .alreadyPreserved
                        deferredWindow.close()
                    } else {
                        // User toggled diagnostics opt-out or received newer parent metadata during
                        // the suspended probe: route through normal `windowShouldClose` so the new
                        // exclusion/metadata is persisted to disk rather than discarded (H22-44)!
                        self.pendingCloseFingerprint = self.currentPersistedEditFingerprint()
                        self.resumePendingCloseIfReady()
                    }
                    return
                }
                self.resumePendingCloseIfReady()
            }
        }
    }

    @objc private func switchAlternateSnapshot() {
        guard !retainedAlternates.isEmpty else { return }
        cancelPendingCloseLeavingWindowOpen()
        commitCurrentEditorText()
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
            customDiagnostics: draft.customDiagnostics,
            notes: draft.notes,
            textEditRevision: draft.textEditRevision
        )
        // Rotate through ALL retained conflict snapshots in order and restore ALL four revision &
        // consent metadata fields atomically using `restoreNotes` so later sync never compares
        // values against stale revisions (H16-03, H17-14).
        let next = retainedAlternates.removeFirst()
        retainedAlternates.append(current)
        activeSnapshotID = next.id
        sampleSlot = next.sampleSlot
        documentSlot = next.documentSlot
        previousDocumentSlot = next.previousDocumentSlot
        activeModeIndex = next.activeModeIndex
        draft.includeDiagnostics = next.includeDiagnostics
        draft.diagnosticsEditRevision = next.diagnosticsEditRevision
        draft.diagnosticsContentRevision = next.diagnosticsContentRevision
        draft.explicitDiagnosticsChoice = next.explicitDiagnosticsChoice
        draft.customDiagnostics = next.customDiagnostics
        draft.restoreNotes(next.notes)
        draft.textEditRevision = next.textEditRevision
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
        guard !isSpillRestoreInFlight, !isSpillSaveInFlight else { return }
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
            Self.rotateSpillIOQueueAfterTimeout()
            self.presentUnreadableSpillRecovery(error: timeoutErr)
            self.cancelPendingCloseLeavingWindowOpen()
            self.updateActionAvailability()
            self.completeTerminationProbeWaitIfNeeded()
        }
        activeSpillProbeWatchdog = retryWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: retryWatchdog)

        Self.spillIOQueue.async { [weak self] in
            var restoredItems: [(state: PreservedMaterialState, url: URL)] = []
            var unreadableItems: [(error: Error, url: URL)] = []
            var directoryScanError: Error? = nil
            do {
                let candidateURLs = try Self.listIncidentSpillURLsOnWorker(for: id, in: dir, enumerator: enumerator)
                for fileURL in candidateURLs {
                    switch Self.loadSpillStateOnWorker(at: fileURL, maxTotalBytes: maxTotal, reader: reader) {
                    case .absent:
                        continue
                    case .restored(let st, let url):
                        restoredItems.append((st, url))
                    case .unreadable(let err, let url):
                        unreadableItems.append((err, url))
                    }
                }
            } catch {
                directoryScanError = error
            }
            DispatchQueue.main.async {
                guard let self, !self.isClosed, self.spillRestoreToken == capturedToken else { return }
                self.activeSpillProbeWatchdog?.cancel()
                self.activeSpillProbeWatchdog = nil
                self.isSpillRestoreInFlight = false
                defer { self.completeTerminationProbeWaitIfNeeded() }
                self.updateActionAvailability()
                let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }

                if let directoryScanError {
                    self.hasUncertainSpillInventory = true
                    self.hasProtectedUnreadableSpill = true
                    var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                    rec.hasUncertainDirectoryInventory = true
                    rec.lastError = directoryScanError
                    Self.spillProtectionByIncident[id] = rec
                    Self.incidentsWithSpillFiles.insert(id)
                    self.presentUnreadableSpillRecovery(error: directoryScanError)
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
                    self.hasProtectedUnreadableSpill = false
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
                    Self.incidentsWithSpillFiles.remove(id)
                    Self.spillSummaryByIncident.removeValue(forKey: id)
                    self.syncSpillRecoveryVisibility()
                    self.resumePendingCloseIfReady()
                    return
                }

                if let firstUnreadable = unreadableItems.first {
                    var rec = Self.spillProtectionByIncident[id] ?? SpillProtectionRecord()
                    rec.protectedFilenames.formUnion(unreadableItems.map { $0.url.lastPathComponent })
                    rec.protectedFilenames.formUnion(restoredItems.map { $0.url.lastPathComponent })
                    rec.lastError = firstUnreadable.error
                    Self.spillProtectionByIncident[id] = rec
                    Self.incidentsWithSpillFiles.insert(id)
                    self.hasProtectedUnreadableSpill = true
                    self.presentUnreadableSpillRecovery(error: firstUnreadable.error)
                    self.cancelPendingCloseLeavingWindowOpen()
                    return
                }

                let hasMultipleReadable = restoredItems.count >= 2
                let currentHasNewEdits = hasMultipleReadable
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
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.setStatus(.key("Kept your current edits. Previously saved copy remains on disk until discarded."))
                    return
                }

                if choice == .keepBoth {
                    // H15-07, H16-03, H17-01, H17-12, H17-13:
                    // 1. Resolve winning diagnostic consent/content/notes ONCE BEFORE building `proposedCombined`.
                    // 2. Compare exact saved bytes & metadata before collapsing equal IDs (assign fresh ID if diverging).
                    // 3. Verify EVERY distinct saved snapshot is present in `proposedCombined` before retiring disk files.
                    // 4. Track oversized combined disk writes under `isSpillSaveInFlight` + `beginTrackedSpillSave()` so quit waits!
                    self.commitCurrentEditorText()
                    var winningIncludeDiagnostics = self.draft.includeDiagnostics
                    var winningDiagEditRev = self.draft.diagnosticsEditRevision
                    var winningExplicitChoice = self.draft.explicitDiagnosticsChoice
                    var winningCustomDiagnostics = self.draft.customDiagnostics
                    var winningDiagContentRev = self.draft.diagnosticsContentRevision
                    var winningNotes = self.draft.notes
                    var winningTextEditRev = self.draft.textEditRevision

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
                        }
                        if st.textEditRevision > winningTextEditRev {
                            winningNotes = st.notes
                            winningTextEditRev = st.textEditRevision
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
                        customDiagnostics: winningCustomDiagnostics,
                        notes: winningNotes,
                        textEditRevision: winningTextEditRev
                    )
                    var mergedAlternates: [RetainedConflictSnapshot] = []
                    var requiredDistinctSnapshots: [RetainedConflictSnapshot] = [currentSnap]
                    func appendUnique(_ incoming: RetainedConflictSnapshot) {
                        if incoming.matchesContent(of: currentSnap) { return }
                        if mergedAlternates.contains(where: { $0.matchesContent(of: incoming) }) { return }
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
                        for snap in item.state.allDistinctSnapshots() {
                            appendUnique(snap)
                        }
                    }

                    let proposedCombined = PreservedMaterialState(
                        stateVersion: UUID(),
                        activeSnapshotID: self.activeSnapshotID,
                        sampleSlot: self.sampleSlot,
                        documentSlot: self.documentSlot,
                        previousDocumentSlot: self.previousDocumentSlot,
                        activeModeIndex: self.activeModeIndex,
                        includeDiagnostics: winningIncludeDiagnostics,
                        diagnosticsEditRevision: winningDiagEditRev,
                        diagnosticsContentRevision: winningDiagContentRev,
                        explicitDiagnosticsChoice: winningExplicitChoice,
                        customDiagnostics: winningCustomDiagnostics,
                        notes: winningNotes,
                        textEditRevision: winningTextEditRev,
                        alternateSnapshot: mergedAlternates.first,
                        additionalAlternates: Array(mergedAlternates.dropFirst())
                    )
                    let combinedSnapshots = proposedCombined.allDistinctSnapshots()
                    let allDistinctPreserved = requiredDistinctSnapshots.allSatisfy { req in
                        combinedSnapshots.contains { $0.matchesContent(of: req) }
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
                        // On failure, NEVER overwrite live editor choices or diagnostics opt-out (H18-06).
                        guard consumedDiskFiles else {
                            self.updateFiles()
                            self.updateActionAvailability()
                            self.syncSpillRecoveryVisibility()
                            return false
                        }
                        self.hasUserEditedLocalMaterials = true
                        // Merge only fields untouched while Keep Both I/O ran so a mid-write
                        // diagnostic opt-out or note edit is NEVER reverted (H18-06).
                        if !diagToggleChanged {
                            self.draft.includeDiagnostics = winningIncludeDiagnostics
                            self.draft.diagnosticsEditRevision = winningDiagEditRev
                            self.draft.explicitDiagnosticsChoice = winningExplicitChoice
                        }
                        if !diagContentChanged {
                            self.draft.customDiagnostics = winningCustomDiagnostics
                            self.draft.diagnosticsContentRevision = winningDiagContentRev
                        }
                        if !notesChanged {
                            self.draft.restoreNotes(winningNotes)
                            self.draft.textEditRevision = winningTextEditRev
                        }
                        // H23-02: Reconcile live `retainedAlternates` with `mergedAlternates` by
                        // exact snapshot content so any edits/displaced documents appended while
                        // Keep Both disk I/O was in flight are NEVER erased on adoption!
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
                            customDiagnostics: self.draft.customDiagnostics,
                            notes: self.draft.notes,
                            textEditRevision: self.draft.textEditRevision
                        )
                        let liveAlternatesBeforeAdopt = self.retainedAlternates
                        var reconciledAlternates: [RetainedConflictSnapshot] = []
                        func appendReconciled(_ incoming: RetainedConflictSnapshot) {
                            if incoming.matchesContent(of: liveActiveSnap) { return }
                            if reconciledAlternates.contains(where: { $0.matchesContent(of: incoming) }) { return }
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
                        self.hasProtectedUnreadableSpill = false
                        self.hasSpillConflict = false
                        self.pendingPrimarySpillConflictState = nil
                        self.pendingSecondarySpillConflictState = nil
                        self.spillRecoveryIncident = nil
                        self.spillRecoveryDraft = nil
                        self.spillRecoveryMessageKey = nil
                        self.protectedDiskSnapshotsOnOpen = []
                        Self.spillProtectionByIncident.removeValue(forKey: id)
                        self.resourceSelectionRevision &+= 1
                        self.invalidatePendingZIP(clearStatusMessage: false)
                        self.updateFiles()
                        self.updateActionAvailability()
                        self.syncSpillRecoveryVisibility()
                        return localEditsChanged
                    }

                    let finishKeepBothPresentation: (Bool, Bool) -> Void = { [weak self] consumedDiskFiles, hadMidWriteLocalEdits in
                        guard let self, !self.isClosed else { return }
                        if consumedDiskFiles {
                            // H16-24 & H17-48: Announce Keep Both result via `.announcementRequested`
                            // without falsely posting `.focusedUIElementChanged` while editing focus stays put.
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

                    if proposedCombined.approximateByteSize <= Self.maxPreservedByteBudget {
                        // H18-04: Adopt merged editor state SYNCHRONOUSLY BEFORE scheduling disk
                        // cleanup so closing the window mid-removal preserves BOTH merged versions!
                        _ = applyAdoptedKeepBothState(true)
                        let survivingCombined = self.currentPreservedStateSnapshot(version: proposedCombined.stateVersion ?? UUID())
                        Self.storePreservedStateInMemory(survivingCombined, for: id)
                        Self.incidentsWithSpillFiles.remove(id)
                        Self.unresolvedFailedSpillByIncident.removeValue(forKey: id)
                        finishKeepBothPresentation(true, false)
                        Self.spillIOQueue.async {
                            for fileURL in diskURLsToRetire { try? effectiveRemover(fileURL) }
                        }
                    } else {
                        // Combined exceeds RAM budget: track the entire merge save under the same
                        // bounded save lifecycle (`isSpillSaveInFlight`, `spillSaveOperationToken`,
                        // `activeSpillSaveWatchdog`, commit ownership, and `beginTrackedSpillSave`)
                        // so timeouts and cancelled quits unlock the editor and fence late writes
                        // (H16-03, H17-13, H18-06, H18-07, H23-01, H23-19).
                        self.isSpillSaveInFlight = true
                        self.spillSaveOperationToken &+= 1
                        let capturedSaveOpToken = self.spillSaveOperationToken
                        let commitOwner = Self.beginSpillCommitOwnership(for: id)
                        self.activeSpillCommitOwner = commitOwner
                        let saveToken = Self.beginTrackedSpillSave(for: id)
                        self.activeTrackedSpillSaveToken = saveToken
                        self.updateActionAvailability()

                        self.activeSpillSaveWatchdog?.cancel()
                        let mergeWatchdog = DispatchWorkItem { [weak self] in
                            guard let self, !self.isClosed, self.spillSaveOperationToken == capturedSaveOpToken, self.isSpillSaveInFlight else { return }
                            Self.invalidateSpillCommitOwnership(for: id, expectedOwner: commitOwner)
                            if self.activeSpillCommitOwner == commitOwner { self.activeSpillCommitOwner = nil }
                            self.spillSaveOperationToken &+= 1
                            self.isSpillSaveInFlight = false
                            self.hadSpillSaveFailureBeforeManualRescue = true
                            if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                            Self.rotateSpillIOQueueAfterTimeout()
                            _ = applyAdoptedKeepBothState(false)
                            Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: false)
                            finishKeepBothPresentation(false, false)
                        }
                        self.activeSpillSaveWatchdog = mergeWatchdog
                        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: mergeWatchdog)

                        let existingProtectedNames = Set(diskURLsToRetire.map { $0.lastPathComponent })
                        let redundancy = Self.captureQuotaRedundancySnapshot(
                            writingIncidentID: id,
                            protectedIncidentFilenames: existingProtectedNames
                        )
                        let unretiredRedundancy = QuotaRedundancySnapshot(
                            protectedFilenames: redundancy.protectedFilenames.subtracting(existingProtectedNames),
                            backedVersionByFilename: redundancy.backedVersionByFilename,
                            backedVersionByIncidentPrefix: redundancy.backedVersionByIncidentPrefix
                        )
                        Self.spillIOQueue.async { [weak self] in
                            var writeOutcome = Self.writeSpillStateOnWorker(
                                proposedCombined,
                                for: id,
                                protectedIncidentFilenames: existingProtectedNames,
                                commitOwner: commitOwner,
                                useExclusiveVersionedFilename: true,
                                retireUnprotectedSiblingsOnCommit: false,
                                dir: dir,
                                maxEntryBytes: maxEntry,
                                maxTotalBytes: maxTotal,
                                redundancy: redundancy,
                                reader: reader,
                                writer: writer,
                                remover: remover,
                                enumerator: enumerator
                            )
                            if case .quotaExceeded = writeOutcome, Self.isSpillCommitOwner(commitOwner, for: id) {
                                // H19-11: Pick whichever retiring slot (primary, secondary, or versioned)
                                // allows replacing that slot in place within `maxTotal` BEFORE deleting
                                // any other copy (e.g. replacing a 26 MiB secondary while keeping an
                                // 18 MiB primary intact during atomic rename).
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
                                        for file in files where file.pathExtension == "json" {
                                            guard let vals = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                                                  vals.isRegularFile == true,
                                                  vals.isSymbolicLink != true,
                                                  let sz = vals.fileSize, sz >= 0 else { continue }
                                            collected.append((file, vals.contentModificationDate ?? .distantPast, sz))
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
                                if let fittingTargetName, Self.isSpillCommitOwner(commitOwner, for: id) {
                                    writeOutcome = Self.writeSpillStateOnWorker(
                                        proposedCombined,
                                        for: id,
                                        protectedIncidentFilenames: [],
                                        preferredTargetName: fittingTargetName,
                                        commitOwner: commitOwner,
                                        useExclusiveVersionedFilename: false,
                                        retireUnprotectedSiblingsOnCommit: false,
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
                            if case .succeeded(let targetURL) = writeOutcome {
                                if Self.isSpillCommitOwner(commitOwner, for: id) {
                                    writtenURL = targetURL
                                    for fileURL in diskURLsToRetire where fileURL.lastPathComponent != targetURL.lastPathComponent {
                                        guard Self.isSpillCommitOwner(commitOwner, for: id) else { break }
                                        try? effectiveRemover(fileURL)
                                    }
                                } else if !existingProtectedNames.contains(targetURL.lastPathComponent) {
                                    try? effectiveRemover(targetURL)
                                }
                            }
                            DispatchQueue.main.async {
                                guard let self else {
                                    if let writtenURL,
                                       !Self.isSpillCommitOwner(commitOwner, for: id),
                                       !existingProtectedNames.contains(writtenURL.lastPathComponent) {
                                        Self.spillIOQueue.async { try? effectiveRemover(writtenURL) }
                                    }
                                    Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: false)
                                    return
                                }
                                guard self.spillSaveOperationToken == capturedSaveOpToken else {
                                    // H23-01 / H23-19: Timed-out or thawed merge finished late;
                                    // remove ONLY its exclusive new artifact if not adopted/protected.
                                    if let writtenURL,
                                       !Self.isSpillCommitOwner(commitOwner, for: id),
                                       !existingProtectedNames.contains(writtenURL.lastPathComponent),
                                       self.adoptedBackingSpillOnDisk?.filename != writtenURL.lastPathComponent,
                                       !Self.protectedFilenames(for: id).contains(writtenURL.lastPathComponent) {
                                        Self.spillIOQueue.async { try? effectiveRemover(writtenURL) }
                                    }
                                    return
                                }
                                self.activeSpillSaveWatchdog?.cancel()
                                self.activeSpillSaveWatchdog = nil
                                if self.activeSpillCommitOwner == commitOwner { self.activeSpillCommitOwner = nil }
                                if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                                self.isSpillSaveInFlight = false
                                if let writtenURL {
                                    Self.preservedStates.removeValue(forKey: id)
                                    Self.spillingEvictedStates.removeValue(forKey: id)
                                    Self.preservedOrder.removeAll { $0 == id }
                                    Self.incidentsWithSpillFiles.insert(id)
                                    Self.recordSpillSummary(Self.spillSummary(for: proposedCombined), for: id, mergeWithExisting: false)
                                    let hadMidWriteEdits = applyAdoptedKeepBothState(true)
                                    // H22-02 / H23-02: ALWAYS adopt the exact merged filename and combined state
                                    // as the durable baseline on disk (even if new edits arrived mid-write)
                                    // and retire obsolete pointers so Discard Edits never deletes the
                                    // sole merged file and subsequent close/quit saves newer live edits!
                                    self.adoptedBackingSpillOnDisk = (filename: writtenURL.lastPathComponent, state: proposedCombined)
                                    if !hadMidWriteEdits, let ver = proposedCombined.stateVersion {
                                        Self.activeEditorAdoptedSlotVersions[id] = [writtenURL.lastPathComponent: ver]
                                    } else {
                                        Self.activeEditorAdoptedSlotVersions.removeValue(forKey: id)
                                    }
                                    Self.finishTrackedSpillSave(
                                        saveToken,
                                        incidentID: id,
                                        durableForLatestRevision: !hadMidWriteEdits
                                    )
                                    finishKeepBothPresentation(true, hadMidWriteEdits)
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
                    }
                    return
                }

                // `.useRestored` (H18-05): When >= 2 distinct readable versions exist on disk,
                // let the user select which version to restore and keep ALL unchosen distinct
                // versions protected on disk instead of silently deleting unlisted versions!
                var distinctRestored: [(url: URL, state: PreservedMaterialState)] = []
                var duplicateURLsByDistinctIndex: [[URL]] = []
                for item in restoredItems {
                    let snap = item.state.asConflictSnapshot()
                    if let existingIdx = distinctRestored.firstIndex(where: { existing in
                        existing.state.asConflictSnapshot().matchesContent(of: snap)
                            && existing.state.allAlternates.count == item.state.allAlternates.count
                            && zip(existing.state.allAlternates, item.state.allAlternates).allSatisfy { $0.matchesContent(of: $1) }
                    }) {
                        duplicateURLsByDistinctIndex[existingIdx].append(item.url)
                    } else {
                        distinctRestored.append((url: item.url, state: item.state))
                        duplicateURLsByDistinctIndex.append([item.url])
                    }
                }

                let chosenIndex: Int
                if distinctRestored.count >= 2 {
                    let choices: [SpillRestoreVersionChoice] = distinctRestored.enumerated().map { idx, item in
                        let samplePreview = item.state.sampleSlot.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        let docPreview = item.state.documentSlot?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let rawSnippet = !samplePreview.isEmpty ? samplePreview : docPreview
                        let snippet = rawSnippet.isEmpty
                            ? item.url.lastPathComponent
                            : String(rawSnippet.prefix(48)).replacingOccurrences(of: "\n", with: " ")
                        let sizeLabel = Self.formattedByteCount(item.state.approximateByteSize)
                        return SpillRestoreVersionChoice(
                            filename: item.url.lastPathComponent,
                            preview: "#\(idx + 1) · \(sizeLabel) · \(snippet)",
                            sampleText: item.state.sampleSlot.text,
                            documentText: item.state.documentSlot?.text,
                            approximateByteSize: item.state.approximateByteSize
                        )
                    }
                    if let picker = Self.chooseSpillRestoreVersionForTesting {
                        guard let picked = picker(self, choices), distinctRestored.indices.contains(picked) else {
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
                            self.cancelPendingCloseLeavingWindowOpen()
                            return
                        }
                        chosenIndex = max(0, min(popup.indexOfSelectedItem, distinctRestored.count - 1))
                    }
                } else {
                    chosenIndex = 0
                }

                let chosenItem = distinctRestored[chosenIndex]
                let chosenURLsToRemove = duplicateURLsByDistinctIndex[chosenIndex]
                let remainingDistinct = distinctRestored.enumerated()
                    .filter { $0.offset != chosenIndex }
                    .map { $0.element }

                self.adoptLoadedSpillState(chosenItem.state)
                if let ver = chosenItem.state.stateVersion {
                    Self.activeEditorAdoptedSlotVersions[id, default: [:]][chosenItem.url.lastPathComponent] = ver
                }
                self.hasProtectedUnreadableSpill = false
                self.spillRecoveryIncident = nil
                self.spillRecoveryDraft = nil
                self.resourceSelectionRevision &+= 1
                self.invalidatePendingZIP(clearStatusMessage: false)
                if remainingDistinct.isEmpty {
                    self.hasSpillConflict = false
                    self.pendingPrimarySpillConflictState = nil
                    self.pendingSecondarySpillConflictState = nil
                    self.spillRecoveryMessageKey = nil
                    self.spillConflictBannerState = nil
                    self.protectedDiskSnapshotsOnOpen = []
                    Self.spillProtectionByIncident.removeValue(forKey: id)
                    let keepChosenBacking = chosenItem.state.approximateByteSize > Self.maxPreservedByteBudget
                    if keepChosenBacking {
                        self.adoptedBackingSpillOnDisk = (filename: chosenItem.url.lastPathComponent, state: chosenItem.state)
                        Self.incidentsWithSpillFiles.insert(id)
                    } else {
                        self.adoptedBackingSpillOnDisk = nil
                        Self.incidentsWithSpillFiles.remove(id)
                    }
                    self.syncSpillRecoveryVisibility()
                    self.setStatus(.key("Restored previous draft notes.", tone: .success))
                    let urlsToRemove = keepChosenBacking
                        ? chosenURLsToRemove.filter { $0 != chosenItem.url }
                        : chosenURLsToRemove
                    if !urlsToRemove.isEmpty {
                        Self.spillIOQueue.async {
                            for url in urlsToRemove { try? effectiveRemover(url) }
                        }
                    }
                    self.resumePendingCloseIfReady()
                } else {
                    // Retain every unchosen distinct version protected on disk so no third/middle
                    // version is ever silently deleted without explicit selection or discard (H18-05).
                    // H23-03: Also keep a representative backing file for an oversized chosen version
                    // and remove ONLY proven redundant duplicates so a later Discard Edits leaves
                    // both the restored oversized version and unchosen versions recoverable!
                    let remainingNames = Set(remainingDistinct.map { $0.url.lastPathComponent })
                    Self.spillProtectionByIncident[id] = SpillProtectionRecord(
                        protectedFilenames: remainingNames,
                        lastError: nil
                    )
                    Self.incidentsWithSpillFiles.insert(id)
                    let keepChosenBacking = chosenItem.state.approximateByteSize > Self.maxPreservedByteBudget
                    if keepChosenBacking {
                        self.adoptedBackingSpillOnDisk = (filename: chosenItem.url.lastPathComponent, state: chosenItem.state)
                    } else {
                        self.adoptedBackingSpillOnDisk = nil
                    }
                    self.protectedDiskSnapshotsOnOpen = remainingDistinct.map { ($0.url.lastPathComponent, $0.state) }
                    self.hasSpillConflict = true
                    self.pendingPrimarySpillConflictState = remainingDistinct.first?.state
                    self.pendingSecondarySpillConflictState = remainingDistinct.count >= 2 ? remainingDistinct.last?.state : nil
                    self.presentConflictSpillRecovery(diskCount: remainingDistinct.count, hasUnsavedLocalEdit: true)
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.setStatus(.key("Restored selected draft. Other saved versions remain protected on disk until resolved or discarded.", tone: .warning))
                    let urlsToRemove = keepChosenBacking
                        ? chosenURLsToRemove.filter { $0 != chosenItem.url }
                        : chosenURLsToRemove
                    if !urlsToRemove.isEmpty {
                        Self.spillIOQueue.async {
                            for url in urlsToRemove { try? effectiveRemover(url) }
                        }
                    }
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
        let busy = isChoosingDocument || isValidatingResources || isSpillRestoreInFlight || isSpillSaveInFlight || !hasCompletedInitialSpillProbe
        let hasSelection = activeSlot != nil && !busy
        saveButton.isEnabled = hasSelection && prepareZIPArbiter == nil && zipCommitArbiter == nil
        openPageButton.isEnabled = hasSelection
        showZIPButton.isEnabled = !busy && packageURL != nil && packageDigestSHA256 != nil && packageSelectionRevision == resourceSelectionRevision
        retrySpillRestoreButton.isEnabled = !isSpillRestoreInFlight && !isSpillSaveInFlight
        let wasSwitchHidden = switchAlternateSnapshotButton.isHidden
        switchAlternateSnapshotButton.isHidden = retainedAlternates.isEmpty
        switchAlternateSnapshotButton.isEnabled = !isSpillRestoreInFlight && !isSpillSaveInFlight && !retainedAlternates.isEmpty
        if wasSwitchHidden && !switchAlternateSnapshotButton.isHidden {
            // H22-36: Announce newly available saved draft versions when Switch Saved Draft appears.
            let announcement = ErrorFeedback.text("Switch Saved Draft")
            let userInfo: [NSAccessibility.NotificationUserInfoKey: Any] = [
                .announcement: announcement,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
            let target: Any = window ?? switchAlternateSnapshotButton
            Self.accessibilityNotificationObserverForTesting?(target, .announcementRequested, userInfo)
            NSAccessibility.post(element: target, notification: .announcementRequested, userInfo: userInfo)
        }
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
        activeSnapshotID = UUID()
        resourceSelectionRevision &+= 1
        // Detach any obsolete slow-volume resource validation immediately on selection edit (H10-47).
        validatingResourceSelectionRevision = nil
        activeResourceValidationWatchdog?.cancel()
        activeResourceValidationWatchdog = nil
        // Abandoning an in-flight document load via text edit clears its busy status and re-enables actions (H8-27).
        if isChoosingDocument {
            isChoosingDocument = false
            activeDocumentChooseToken &+= 1
            activeDocumentChooseWatchdog?.cancel()
            activeDocumentChooseWatchdog = nil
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
        draft.includeDiagnostics = include.state == .on
        draft.diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: draft.incident.id)
        draft.explicitDiagnosticsChoice = true
        activeSnapshotID = UUID()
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

        // H22-37: Compare byte-bearing notes and diagnostics via UTF-8 equality so NFC/NFD edits
        // are never collapsed by Swift string equality.
        if incoming.textEditRevision > draft.textEditRevision ||
            (draft.textEditRevision == 0 && incoming.textEditRevision == 0 && !Self.utf8Equal(incoming.notes, draft.notes) && !incoming.notes.isEmpty) {
            if !Self.utf8Equal(draft.notes, incoming.notes) || draft.textEditRevision != incoming.textEditRevision {
                draft.notes = incoming.notes
                draft.textEditRevision = max(draft.textEditRevision, incoming.textEditRevision)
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
                draft.includeDiagnostics = incoming.includeDiagnostics
                draft.diagnosticsEditRevision = max(draft.diagnosticsEditRevision, incoming.diagnosticsEditRevision)
                draft.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice || incoming.explicitDiagnosticsChoice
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
                draft.diagnosticsContentRevision != incoming.diagnosticsContentRevision {
                draft.customDiagnostics = incoming.customDiagnostics
                draft.diagnosticsContentRevision = max(draft.diagnosticsContentRevision, incoming.diagnosticsContentRevision)
                stateChanged = true
            }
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

    @objc private func changeMaterialMode() {
        cancelPendingCloseLeavingWindowOpen()
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        // Switching active mode detaches any obsolete slow-volume resource validation (H10-47).
        validatingResourceSelectionRevision = nil
        activeResourceValidationWatchdog?.cancel()
        activeResourceValidationWatchdog = nil
        if isChoosingDocument {
            isChoosingDocument = false
            activeDocumentChooseToken &+= 1
            activeDocumentChooseWatchdog?.cancel()
            activeDocumentChooseWatchdog = nil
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
        cancelPendingCloseLeavingWindowOpen()
        // Commit any unsaved edits in the currently active sample/editor before restoring the prior document (H5-07).
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        validatingResourceSelectionRevision = nil
        activeResourceValidationWatchdog?.cancel()
        activeResourceValidationWatchdog = nil
        isChoosingDocument = false
        activeDocumentChooseToken &+= 1
        activeDocumentChooseWatchdog?.cancel()
        activeDocumentChooseWatchdog = nil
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
                        customDiagnostics: draft.customDiagnostics,
                        notes: draft.notes,
                        textEditRevision: draft.textEditRevision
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
            activeSnapshotID = UUID()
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
                        customDiagnostics: draft.customDiagnostics,
                        notes: draft.notes,
                        textEditRevision: draft.textEditRevision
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
            // Capture safe material-read incident without attaching the failed document (H10-49).
            let incident = ErrorFeedback.capture(
                DocumentOpenSupport.failureKind(for: error),
                error: error,
                reason: DocumentOpenSupport.failureReason(for: error, url: url),
                stage: "material-read"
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
        commitChosenDocumentResult(Result { try FeedbackReproduction.document(url) }, url: url)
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
        isChoosingDocument = true
        validatingResourceSelectionRevision = nil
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
        activeDocumentChooseWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.activeDocumentChooseToken == chooseToken, self.isChoosingDocument else { return }
            self.activeDocumentChooseToken &+= 1
            self.isChoosingDocument = false
            self.clearBusyDocumentStatus(forToken: chooseToken)
            self.cancelPendingCloseLeavingWindowOpen()
            self.setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: timeoutErr, reason: .operationFailed, stage: "material-read"))
            self.updateActionAvailability()
        }
        activeDocumentChooseWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: watchdog)

        let reader = documentReaderForTesting ?? { try FeedbackReproduction.document($0) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try reader(url) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeDocumentChooseToken == chooseToken else { return }
                self.activeDocumentChooseWatchdog?.cancel()
                self.activeDocumentChooseWatchdog = nil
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
                self.commitChosenDocumentResult(result, url: url)
                if hadUntouchedPendingClose && self.lastFailureIncident == nil {
                    self.pendingCloseFingerprint = self.currentPersistedEditFingerprint()
                    self.resumePendingCloseIfReady()
                } else {
                    self.cancelPendingCloseLeavingWindowOpen()
                }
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
        cancelPendingCloseLeavingWindowOpen()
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
        activeResourceValidationWatchdog?.cancel()
        let validationWatchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.validatingResourceSelectionRevision == capturedSelectionRev else { return }
            self.validatingResourceSelectionRevision = nil
            self.resourceSelectionRevision &+= 1
            self.cancelPendingCloseLeavingWindowOpen()
            self.setStatus(.key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", tone: .error))
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: timeoutErr, reason: .operationFailed, stage: "material-validate"))
            self.updateActionAvailability()
            completion?(false)
        }
        activeResourceValidationWatchdog = validationWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: validationWatchdog)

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
                    self.activeResourceValidationWatchdog?.cancel()
                    self.activeResourceValidationWatchdog = nil
                    self.validatingResourceSelectionRevision = nil
                }
                guard !self.isClosed,
                      self.resourceSelectionRevision == capturedSelectionRev,
                      self.activeModeIndex == 1,
                      var currentDoc = self.documentSlot,
                      currentDoc.originalURL == originalURL else {
                    // H22-42: Stale resource validation must NEVER dismiss a resumed editing session!
                    self.cancelPendingCloseLeavingWindowOpen()
                    self.updateActionAvailability()
                    completion?(false)
                    return
                }
                let hadUntouchedPendingClose = self.pendingCloseAfterBusyOperation
                    && (self.pendingCloseFingerprint == nil || self.pendingCloseFingerprint == self.currentPersistedEditFingerprint())
                if valid {
                    let hadZIP = (self.zipCommitArbiter != nil) || (self.packageURL != nil)
                    currentDoc.resources = selectedURLs
                    self.documentSlot = currentDoc
                    self.hasUserEditedLocalMaterials = true
                    self.activeSnapshotID = UUID()
                    self.resourceSelectionRevision &+= 1
                    self.clearOperationFailure()
                    self.invalidatePendingZIP()
                    if !hadZIP, case .key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", _) = self.currentStatusKind {
                        self.setStatus(.none)
                    }
                    self.updateFiles()
                    self.updateActionAvailability()
                    if hadUntouchedPendingClose {
                        self.pendingCloseFingerprint = self.currentPersistedEditFingerprint()
                        self.resumePendingCloseIfReady()
                    } else {
                        self.cancelPendingCloseLeavingWindowOpen()
                    }
                    completion?(true)
                } else {
                    self.setStatus(.key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, reason: .invalidInput, stage: "material-validate"))
                    self.cancelPendingCloseLeavingWindowOpen()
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
        cancelPendingCloseLeavingWindowOpen()
        let hadZIP = (zipCommitArbiter != nil) || (packageURL != nil)
        resourceSelectionRevision &+= 1
        validatingResourceSelectionRevision = nil
        activeResourceValidationWatchdog?.cancel()
        activeResourceValidationWatchdog = nil
        if isChoosingDocument {
            isChoosingDocument = false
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
        let afterReleaseHook = afterZIPPublicationReleaseForTesting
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
            let result: Result<(url: URL, digest: String, publishedRevision: BoundedFileReader.FileRevisionSnapshot?), Error> = Result {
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
                // H23-04: Capture file revision INSIDE the publication operation BEFORE releasing
                // the destination queue so a post-release replacement file cannot inherit credit.
                let publishedRevision = PrivateFileWriter.lstatRevision(at: url)
                return (url, stagedDigest, publishedRevision)
            }
            switch result {
            case .success:
                releaseQueue(.succeeded)
                afterReleaseHook?(url)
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
                    // H23-04: Verify the destination's live revision AND staged archive SHA-256
                    // off the main thread BEFORE granting durable rescue coverage so a file replaced
                    // between queue release and main delivery can never count as a saved copy!
                    if let savedSlot = self.activeSlot, !savedSlot.text.isEmpty {
                        let slotText = savedSlot.text
                        let expectedRev = saved.publishedRevision
                        let expectedDigest = saved.digest
                        let savedURL = saved.url
                        let needsCheck = (customWriter == nil && customWriterWithDigest == nil) || expectedRev != nil
                        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                            let verified: Bool
                            if !needsCheck {
                                verified = true
                            } else if let expectedRev,
                                      let liveRev = PrivateFileWriter.lstatRevision(at: savedURL),
                                      liveRev == expectedRev,
                                      let bytes = try? BoundedFileReader.read(savedURL, maxBytes: FeedbackAttachmentJob.maxArchiveBytes, rejectSymlink: true),
                                      FeedbackAttachmentClient.digest(bytes) == expectedDigest {
                                verified = true
                            } else {
                                verified = false
                            }
                            DispatchQueue.main.async {
                                if let self, !self.isClosed,
                                   self.resourceSelectionRevision == targetSelectionRev,
                                   self.packageURL == savedURL,
                                   self.packageDigestSHA256 == expectedDigest {
                                    if verified {
                                        self.recordDurableCoverage(
                                            forText: slotText,
                                            at: savedURL,
                                            fileRevision: expectedRev,
                                            archiveDigestSHA256: expectedDigest,
                                            requiresDiskSurvivalCheck: needsCheck
                                        )
                                    } else {
                                        self.revokeDurableCoverage(forDestination: savedURL)
                                    }
                                }
                                completion?(.success(savedURL))
                            }
                        }
                    } else {
                        completion?(.success(saved.url))
                    }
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
            activeModeIndex == 1
                && slot.provenance != "user-edited-fallback-sample"
                && slot.provenance != "selected-at-report-time"
                && slot.provenance != "user-edited-sample"
                && slot.originalURL == draft.materialContext?.originalURL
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
        zipOperationRevision &+= 1
        let capturedOpRev = zipOperationRevision
        prepareZIPArbiter?.tryCancelBeforeCommit()
        let arbiter = ZIPCommitArbiter()
        prepareZIPArbiter = arbiter
        updateActionAvailability()
        setStatus(.key("Preparing ZIP…"))
        let origin = resolvedOriginMetadata(for: slot)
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
                    sourceFormat: origin.sourceFormat,
                    windowScope: origin.windowScope,
                    startLineOffset: origin.startLineOffset,
                    startLineUnknown: origin.startLineUnknown,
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
                    self.revokeDurableCoverage(forDestination: url)
                    self.setStatus(.key("The saved ZIP file changed or is no longer available. Save a new ZIP before revealing it.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, reason: .invalidInput, stage: "material-zip-verify"))
                    self.updateActionAvailability()
                case .readFailed(let error):
                    self.packageURL = nil
                    self.packageDigestSHA256 = nil
                    self.packageSelectionRevision = 0
                    self.revokeDurableCoverage(forDestination: url)
                    self.setStatus(.key("Could not read the saved ZIP file. Check permissions or save a new ZIP before revealing it.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: error, stage: "material-zip-verify"))
                    self.updateActionAvailability()
                }
            }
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
            let savedFileRevision: BoundedFileReader.FileRevisionSnapshot?
            switch writeResult {
            case .success:
                savedFileRevision = PrivateFileWriter.lstatRevision(at: url)
                done(.succeeded)
            case .failure:
                savedFileRevision = nil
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
                    // to the exact slot, destination, and revision saved (H14-15, H15-14, H22-01).
                    if isLatestAttempt && self.operationFailureRevision == capturedErrorRev {
                        if self.resourceSelectionRevision == capturedSelectionRev {
                            // Record destination-bound durable coverage for ONLY the saved slot text;
                            // replacing an earlier rescued destination invalidates the earlier slot (H19-09, H20-02, H22-01).
                            self.recordDurableCoverage(
                                forText: text,
                                at: url,
                                fileRevision: savedFileRevision,
                                archiveDigestSHA256: nil,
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
                        self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: error, stage: "material-plain-save"))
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

    private func presentOversizedCloseRecovery(
        spillOutcome: SpillWriteOutcome,
        budgetOutcome: ZIPBudgetProbeOutcome,
        capturedFingerprint: PersistedEditFingerprint
    ) {
        guard !isClosed, currentPersistedEditFingerprint() == capturedFingerprint else { return }
        let offerZIP: Bool = { if case .fits = budgetOutcome { return true }; return false }()
        let confirmedExceedsLimit: Bool = { if case .exceedsLimit = budgetOutcome { return true }; return false }()
        let hasPopulatedText = !populatedPlainTextCandidates().isEmpty
        let offerPlainText = hasPopulatedText || !offerZIP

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
        let incident = ErrorFeedback.capture(.fileRead, error: capturedError, stage: "material-spill-save")
        let incidentDraft = IncidentDraft(incident)
        incidentDraft.includeDocument = false
        incidentDraft.materialContext = nil

        Self.lastOversizedCloseOfferedZIPForTesting = offerZIP
        Self.lastOversizedCloseOfferedPlainTextForTesting = offerPlainText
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
                alert.informativeText = ErrorFeedback.text("Automatic local storage failed. Save a manual copy, keep this window open, or discard these edits.")
            } else if confirmedExceedsLimit {
                alert.messageText = ErrorFeedback.text("Reproduction materials are too large to archive automatically")
                alert.informativeText = ErrorFeedback.text("This selection exceeds the 20 MB ZIP limit. Save the active draft as plain text, keep this window open, or discard edits.")
            } else if offerZIP {
                alert.messageText = ErrorFeedback.text("Reproduction materials are too large to archive automatically")
                alert.informativeText = ErrorFeedback.text("Save a Reproduction ZIP or plain text first, keep this window open, or close and discard these oversized edits.")
            } else {
                // Indeterminate probe (timeout / resource error) or empty active slot: NEVER claim 20 MB size limit (H16-17)!
                alert.messageText = ErrorFeedback.text("Reproduction materials could not be archived automatically")
                alert.informativeText = ErrorFeedback.text("Automatic archiving could not be verified. Save your draft as plain text, keep this window open, or discard edits.")
            }
            // Include a direct "Report This Problem" action in BOTH alert layouts wired to the exact
            // same configured `incidentDraft` shown in `IncidentFeedbackControls` (H17-34).
            if offerZIP {
                alert.addButton(withTitle: ErrorFeedback.text("Keep Open"))
                alert.addButton(withTitle: ErrorFeedback.text("Save Reproduction ZIP…"))
                alert.addButton(withTitle: ErrorFeedback.text("Save Plain Text…"))
                alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
                alert.addButton(withTitle: ErrorFeedback.text("Discard Edits"))
                let resp = Self.oversizedCloseAlertPresenterForTesting?(alert, incidentDraft) ?? alert.runModal()
                let base = NSApplication.ModalResponse.alertThirdButtonReturn.rawValue
                switch resp {
                case .alertSecondButtonReturn: choice = .saveZIP
                case .alertThirdButtonReturn: choice = .savePlainText
                case NSApplication.ModalResponse(rawValue: base + 1): choice = .reportProblem
                case NSApplication.ModalResponse(rawValue: base + 2): choice = .discardAndClose
                default: choice = .keepOpen
                }
            } else {
                alert.addButton(withTitle: ErrorFeedback.text("Keep Open"))
                alert.addButton(withTitle: ErrorFeedback.text("Save Plain Text…"))
                alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
                alert.addButton(withTitle: ErrorFeedback.text("Discard Edits"))
                let resp = Self.oversizedCloseAlertPresenterForTesting?(alert, incidentDraft) ?? alert.runModal()
                let base = NSApplication.ModalResponse.alertThirdButtonReturn.rawValue
                switch resp {
                case .alertSecondButtonReturn: choice = .savePlainText
                case .alertThirdButtonReturn: choice = .reportProblem
                case NSApplication.ModalResponse(rawValue: base + 1): choice = .discardAndClose
                default: choice = .keepOpen
                }
            }
        }
        // H19-09: Keep `unresolvedFailedSpillByIncident` set across Keep Open, Report Problem,
        // and cancelled/failed Save ZIP / Save Plain Text attempts; clear it ONLY on explicit
        // Discard Edits or once a verified save covers the latest dirty revision!
        switch choice {
        case .keepOpen:
            pendingCloseDisposition = .none
        case .saveZIP:
            pendingCloseDisposition = .none
            DispatchQueue.main.async { [weak self] in self?.saveZIP() }
        case .savePlainText:
            pendingCloseDisposition = .none
            DispatchQueue.main.async { [weak self] in self?.savePlainTextDraft() }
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
            // H17-02, H21-03: Limit the oversized-close warning's Discard Edits action strictly to
            // unsaved local edits while preserving BOTH protected saved drafts AND the window's
            // last good adopted backing spill on disk (full draft deletion belongs to parent Discard Draft).
            var keepFilenames = Self.protectedFilenames(for: draft.incident.id)
            if let adopted = adoptedBackingSpillOnDisk {
                keepFilenames.insert(adopted.filename)
            }
            if keepFilenames.isEmpty {
                discardUnsavedKeepFilenames = []
                pendingCloseDisposition = .discard
                hasProtectedUnreadableSpill = false
                hasSpillConflict = false
            } else {
                discardUnsavedKeepFilenames = keepFilenames
                pendingCloseDisposition = .discardUnsavedOnly
            }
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
        if draft.includeDiagnostics && draft.customDiagnostics != nil { return true }
        // H22-01: Include unsaved alternate notes and alternate included custom diagnostics!
        for alt in retainedAlternates {
            if !alt.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            if alt.includeDiagnostics && alt.customDiagnostics != nil { return true }
        }
        return false
    }

    private func survivingRescuedEntriesForCurrentRevision() -> [DurableManualSaveEntry]? {
        guard let rescued = durablyRescuedCompleteFingerprint,
              rescued == currentPersistedEditFingerprint() else {
            return nil
        }
        let populated = allPopulatedSlotCoverageSignatures()
        guard !populated.isEmpty else { return nil }
        guard !hasAnySelectedLocalResources(), !hasAnyUnsavedNotesOrCustomDiagnostics() else {
            return nil
        }
        // Each populated content digest must be backed by a distinct surviving destination entry (H22-01).
        let activeEntries = Array(durablySavedByDestination.values)
        let coveredDigests = Set(activeEntries.map(\.contentDigest))
        guard populated.isSubset(of: coveredDigests) else {
            return nil
        }
        return activeEntries.filter { populated.contains($0.contentDigest) }
    }

    private func isCurrentRevisionFullyRescuedByManualSave() -> Bool {
        survivingRescuedEntriesForCurrentRevision() != nil
    }

    private func recordDurableCoverage(
        forText text: String,
        at url: URL,
        fileRevision: BoundedFileReader.FileRevisionSnapshot?,
        archiveDigestSHA256: String?,
        requiresDiskSurvivalCheck: Bool
    ) {
        guard !text.isEmpty else { return }
        let destKey = url.standardizedFileURL.path
        let digest = Self.textCoverageSignature(text)
        // H22-01 / H23-04: Overwriting the same destination path automatically replaces/invalidates
        // the earlier slot's digest stored for that path, and stores the exact archive SHA-256 for
        // off-main quit verification!
        durablySavedByDestination[destKey] = DurableManualSaveEntry(
            destinationKey: destKey,
            destinationURL: url,
            contentDigest: digest,
            fileRevision: fileRevision,
            archiveDigestSHA256: archiveDigestSHA256,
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
                Self.unresolvedFailedSpillByIncident[draft.incident.id] = Self.currentSpillSaveBatchID
            }
        }
    }

    private func registerTerminationWaitForInFlightProbe() {
        guard !isClosed, (!hasCompletedInitialSpillProbe || isSpillRestoreInFlight) else { return }
        let token = Self.beginTrackedSpillSave(for: draft.incident.id)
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
        let currentSnap = state.asConflictSnapshot()
        return backing.asConflictSnapshot().matchesContent(of: currentSnap)
            && backing.allAlternates.count == state.allAlternates.count
            && zip(backing.allAlternates, state.allAlternates).allSatisfy { $0.matchesContent(of: $1) }
    }

    /// Initiates a tracked asynchronous spill save (or off-main rescued-destination verification
    /// falling back to a spill save if any rescued copy was deleted/replaced) on app termination
    /// whenever an open window has oversized edits or dirty changes newer than its adopted backing
    /// disk spill (H20-03, H21-07, H22-01, H22-03).
    @discardableResult
    internal func startSpillSaveIfNeededForTermination() -> Bool {
        guard !isClosed, !isSpillSaveInFlight, hasCompletedInitialSpillProbe, !isSpillRestoreInFlight else {
            return false
        }
        commitCurrentEditorText()
        let state = currentPreservedStateSnapshot()
        let id = draft.incident.id
        if let adopted = adoptedBackingSpillOnDisk, matchesBackingState(state, backing: adopted.state) {
            return false
        }
        var extraProtected: Set<String> = []
        if hasProtectedUnreadableSpill || hasSpillConflict {
            extraProtected.insert(Self.primarySpillFilename(for: id))
        }
        let protectedForIncident = Self.protectedFilenames(for: id, extraProtected: extraProtected)
        let requireExclusive = hasUncertainSpillInventory || Self.hasUncertainInventory(for: id)
        if !protectedForIncident.isEmpty {
            let alreadyBacked = protectedDiskSnapshotsOnOpen.contains { entry in
                protectedForIncident.contains(entry.filename) && matchesBackingState(state, backing: entry.state)
            }
            if alreadyBacked {
                return false
            }
        }
        let isOversized = state.approximateByteSize > Self.maxPreservedByteBudget
        let isDirtyRestoredSpill = (adoptedBackingSpillOnDisk != nil)
        guard isOversized || isDirtyRestoredSpill else {
            return false
        }
        // H22-01 / H23-04 / H23-19: Never blindly bypass quit protection based on in-memory rescue
        // records alone — verify surviving rescued files (revision + staged archive SHA-256) off the
        // main thread, AND run under the same bounded watchdog + commit ownership lifecycle as close!
        let rescuedEntries = survivingRescuedEntriesForCurrentRevision()
        isSpillSaveInFlight = true
        spillSaveOperationToken &+= 1
        let capturedSaveOpToken = spillSaveOperationToken
        let commitOwner = Self.beginSpillCommitOwnership(for: id)
        activeSpillCommitOwner = commitOwner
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

        activeSpillSaveWatchdog?.cancel()
        let terminationWatchdog = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.spillSaveOperationToken == capturedSaveOpToken, self.isSpillSaveInFlight else { return }
            Self.invalidateSpillCommitOwnership(for: id, expectedOwner: commitOwner)
            if self.activeSpillCommitOwner == commitOwner { self.activeSpillCommitOwner = nil }
            self.spillSaveOperationToken &+= 1
            self.isSpillSaveInFlight = false
            self.hadSpillSaveFailureBeforeManualRescue = true
            if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
            Self.rotateSpillIOQueueAfterTimeout()
            self.setStatus(.key("Automatic local storage failed. Save a manual copy, keep this window open, or discard these edits.", tone: .warning))
            self.updateActionAvailability()
            Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: false)
        }
        activeSpillSaveWatchdog = terminationWatchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.busyOperationTimeout, execute: terminationWatchdog)

        Self.spillIOQueue.async { [weak self] in
            if let rescuedEntries {
                let allSurviving = rescuedEntries.allSatisfy { entry in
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
                    }
                    return true
                }
                if allSurviving {
                    DispatchQueue.main.async {
                        guard let self else {
                            Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: true)
                            return
                        }
                        guard self.spillSaveOperationToken == capturedSaveOpToken else { return }
                        self.activeSpillSaveWatchdog?.cancel()
                        self.activeSpillSaveWatchdog = nil
                        if self.activeSpillCommitOwner == commitOwner { self.activeSpillCommitOwner = nil }
                        if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                        self.isSpillSaveInFlight = false
                        self.updateActionAvailability()
                        let matchesLatestEdits = !self.isClosed && (self.currentPersistedEditFingerprint() == capturedFingerprint)
                        Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: matchesLatestEdits)
                    }
                    return
                }
            }
            let outcome = Self.writeSpillStateOnWorker(
                state,
                for: id,
                protectedIncidentFilenames: protectedForIncident,
                requireExclusiveFreshDestination: requireExclusive,
                commitOwner: commitOwner,
                useExclusiveVersionedFilename: true,
                retireUnprotectedSiblingsOnCommit: protectedForIncident.isEmpty && !requireExclusive,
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
            if case .succeeded(let targetURL) = outcome {
                wroteURL = targetURL
            }
            let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
            DispatchQueue.main.async {
                guard let self else {
                    if let wroteURL, !Self.isSpillCommitOwner(commitOwner, for: id) {
                        Self.spillIOQueue.async { try? effectiveRemover(wroteURL) }
                    }
                    Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: wroteURL != nil && Self.isSpillCommitOwner(commitOwner, for: id))
                    return
                }
                guard self.spillSaveOperationToken == capturedSaveOpToken else {
                    if let wroteURL,
                       !Self.isSpillCommitOwner(commitOwner, for: id),
                       self.adoptedBackingSpillOnDisk?.filename != wroteURL.lastPathComponent,
                       !Self.protectedFilenames(for: id).contains(wroteURL.lastPathComponent) {
                        Self.spillIOQueue.async { try? effectiveRemover(wroteURL) }
                    }
                    return
                }
                self.activeSpillSaveWatchdog?.cancel()
                self.activeSpillSaveWatchdog = nil
                if self.activeSpillCommitOwner == commitOwner { self.activeSpillCommitOwner = nil }
                if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                self.isSpillSaveInFlight = false
                self.updateActionAvailability()
                if let wroteURL {
                    Self.incidentsWithSpillFiles.insert(id)
                    Self.recordSpillSummary(
                        Self.spillSummary(for: state),
                        for: id,
                        mergeWithExisting: !protectedForIncident.isEmpty || requireExclusive
                    )
                    self.adoptedBackingSpillOnDisk = (filename: wroteURL.lastPathComponent, state: state)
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
        return true
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if pendingCloseDisposition == .alreadyPreserved
            || pendingCloseDisposition == .discard
            || pendingCloseDisposition == .discardUnsavedOnly
            || pendingCloseDisposition == .discardManagedByCoordinator {
            return true
        }
        // H16-01, H17-05, H17-32, H22-42: Defer closing while initial spill probe, spill retry, document
        // replacement read, or resource validation is in flight, binding the deferred close to the
        // exact persisted edit fingerprint so resumed editing cancels it cleanly!
        if isSpillRestoreInFlight || !hasCompletedInitialSpillProbe || isChoosingDocument || isValidatingResources {
            pendingCloseAfterBusyOperation = true
            pendingCloseWindow = sender
            pendingCloseFingerprint = currentPersistedEditFingerprint()
            setStatus(.preparingDocument)
            return false
        }
        if isSpillSaveInFlight {
            return false
        }
        pendingCloseDisposition = .none
        let state = currentPreservedStateSnapshot()
        let id = draft.incident.id
        // H20-03: If this window adopted a single readable spill file on open and has zero unsaved
        // edits relative to that durable file, close immediately keeping the exact disk file intact!
        if let adopted = adoptedBackingSpillOnDisk, matchesBackingState(state, backing: adopted.state) {
            pendingCloseDisposition = .alreadyPreserved
            return true
        }
        guard state.approximateByteSize > Self.maxPreservedByteBudget || adoptedBackingSpillOnDisk != nil else {
            return true
        }
        var extraProtected: Set<String> = []
        if hasProtectedUnreadableSpill || hasSpillConflict {
            extraProtected.insert(Self.primarySpillFilename(for: id))
        }
        let protectedForIncident = Self.protectedFilenames(for: id, extraProtected: extraProtected)
        let requireExclusive = hasUncertainSpillInventory || Self.hasUncertainInventory(for: id)
        // H17-02: If the active editor matches an already-saved protected spill snapshot on disk
        // with zero unsaved edits, reuse that protected copy directly without writing a third copy!
        if !protectedForIncident.isEmpty {
            let alreadyBackedOnProtectedDisk = protectedDiskSnapshotsOnOpen.contains { entry in
                protectedForIncident.contains(entry.filename) && matchesBackingState(state, backing: entry.state)
            }
            if alreadyBackedOnProtectedDisk {
                pendingCloseDisposition = .alreadyPreserved
                return true
            }
        }
        // H15-16, H16-02, H16-15, H16-16, H16-17, H22-03, H22-04, H22-41: Veto immediate close
        // while spilling asynchronously on `spillIOQueue` under a bounded operation deadline,
        // preserving uncertain inventory exclusively, adopting the exact written backing on success,
        // and comparing ALL persisted edit revisions on completion!
        isSpillSaveInFlight = true
        spillSaveOperationToken &+= 1
        let capturedSaveOpToken = spillSaveOperationToken
        let commitOwner = Self.beginSpillCommitOwnership(for: id)
        activeSpillCommitOwner = commitOwner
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
            Self.invalidateSpillCommitOwnership(for: id, expectedOwner: commitOwner)
            if self.activeSpillCommitOwner == commitOwner { self.activeSpillCommitOwner = nil }
            self.spillSaveOperationToken &+= 1
            self.isSpillSaveInFlight = false
            self.hadSpillSaveFailureBeforeManualRescue = true
            if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
            self.setStatus(.none)
            self.updateActionAvailability()
            Self.rotateSpillIOQueueAfterTimeout()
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

        Self.spillIOQueue.async { [weak self] in
            let outcome = Self.writeSpillStateOnWorker(
                state,
                for: id,
                protectedIncidentFilenames: protectedForIncident,
                requireExclusiveFreshDestination: requireExclusive,
                commitOwner: commitOwner,
                useExclusiveVersionedFilename: true,
                retireUnprotectedSiblingsOnCommit: protectedForIncident.isEmpty && !requireExclusive,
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
            if case .succeeded(let targetURL) = outcome {
                wroteURL = targetURL
            }
            let effectiveRemover = remover ?? { try FileManager.default.removeItem(at: $0) }
            DispatchQueue.main.async {
                guard let self else {
                    if let wroteURL, !Self.isSpillCommitOwner(commitOwner, for: id) {
                        Self.spillIOQueue.async { try? effectiveRemover(wroteURL) }
                    }
                    Self.finishTrackedSpillSave(saveToken, incidentID: id, durableForLatestRevision: wroteURL != nil && Self.isSpillCommitOwner(commitOwner, for: id))
                    return
                }
                guard self.spillSaveOperationToken == capturedSaveOpToken else {
                    // H22-41 / H23-01: Timed-out spill worker completed late; NEVER overwrite
                    // newer state or re-mark discarded incidents! Remove only its own exclusive file.
                    if let wroteURL,
                       !Self.isSpillCommitOwner(commitOwner, for: id),
                       self.adoptedBackingSpillOnDisk?.filename != wroteURL.lastPathComponent,
                       !Self.protectedFilenames(for: id).contains(wroteURL.lastPathComponent) {
                        Self.spillIOQueue.async { try? effectiveRemover(wroteURL) }
                    }
                    return
                }
                self.activeSpillSaveWatchdog?.cancel()
                self.activeSpillSaveWatchdog = nil
                if self.activeSpillCommitOwner == commitOwner { self.activeSpillCommitOwner = nil }
                if self.activeTrackedSpillSaveToken == saveToken { self.activeTrackedSpillSaveToken = nil }
                self.isSpillSaveInFlight = false
                self.updateActionAvailability()
                if let wroteURL {
                    Self.incidentsWithSpillFiles.insert(id)
                    Self.recordSpillSummary(
                        Self.spillSummary(for: state),
                        for: id,
                        mergeWithExisting: !protectedForIncident.isEmpty || requireExclusive
                    )
                    // H22-04: Adopt the EXACT newly written filename and state BEFORE closing so
                    // `windowWillClose` (`.alreadyPreserved`) never rewrites the parent summary
                    // from an older pre-edit snapshot!
                    self.adoptedBackingSpillOnDisk = (filename: wroteURL.lastPathComponent, state: state)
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
                    if matchesLatestEdits {
                        self.pendingCloseDisposition = .alreadyPreserved
                        sender.close()
                    } else {
                        // User edited text OR toggled Include diagnostics while spill was in flight:
                        // keep window open so newer edits/choices survive (H16-15)!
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
        return false
    }

    func windowWillClose(_ notification: Notification) {
        activeSpillProbeWatchdog?.cancel()
        activeSpillProbeWatchdog = nil
        activeDocumentChooseWatchdog?.cancel()
        activeDocumentChooseWatchdog = nil
        activeResourceValidationWatchdog?.cancel()
        activeResourceValidationWatchdog = nil
        activeSpillSaveWatchdog?.cancel()
        activeSpillSaveWatchdog = nil
        let disposition = pendingCloseDisposition
        pendingCloseDisposition = .none
        pendingCloseAfterBusyOperation = false
        pendingCloseWindow = nil
        pendingCloseFingerprint = nil
        let savedDiscardKeepFilenames = discardUnsavedKeepFilenames
        discardUnsavedKeepFilenames = []
        switch disposition {
        case .alreadyPreserved:
            if let adopted = adoptedBackingSpillOnDisk {
                Self.incidentsWithSpillFiles.insert(draft.incident.id)
                Self.recordSpillSummary(
                    Self.spillSummary(for: adopted.state),
                    for: draft.incident.id,
                    mergeWithExisting: Self.hasProtectedSpill(for: draft.incident.id)
                )
            }
        case .discardUnsavedOnly:
            // H23-01: Invalidate any prior timed-out spill worker ownership before cleaning up.
            Self.invalidateSpillCommitOwnership(for: draft.incident.id)
            // Discard ONLY unsaved local edits while keeping protected disk drafts AND the last
            // good adopted backing version intact (H17-02, H21-03, H22-02).
            var keepFilenames = Self.protectedFilenames(for: draft.incident.id).union(savedDiscardKeepFilenames)
            if let adopted = adoptedBackingSpillOnDisk {
                keepFilenames.insert(adopted.filename)
                Self.incidentsWithSpillFiles.insert(draft.incident.id)
                Self.recordSpillSummary(
                    Self.spillSummary(for: adopted.state),
                    for: draft.incident.id,
                    mergeWithExisting: Self.hasProtectedSpill(for: draft.incident.id)
                )
            }
            Self.unresolvedFailedSpillByIncident.removeValue(forKey: draft.incident.id)
            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: draft.incident.id)
            Self.preservedStates.removeValue(forKey: draft.incident.id)
            Self.spillingEvictedStates.removeValue(forKey: draft.incident.id)
            Self.preservedOrder.removeAll { $0 == draft.incident.id }
            Self.scheduleRemoveUnprotectedSpillFilesAsync(
                for: draft.incident.id,
                keeping: keepFilenames,
                dir: Self.spillDirectory
            )
        case .discard:
            // H23-01: Invalidate any prior timed-out spill worker ownership so it cannot recreate files.
            Self.invalidateSpillCommitOwnership(for: draft.incident.id)
            Self.unresolvedFailedSpillByIncident.removeValue(forKey: draft.incident.id)
            Self.spillProtectionByIncident.removeValue(forKey: draft.incident.id)
            Self.activeEditorAdoptedSlotVersions.removeValue(forKey: draft.incident.id)
            Self.preservedStates.removeValue(forKey: draft.incident.id)
            Self.spillingEvictedStates.removeValue(forKey: draft.incident.id)
            Self.preservedOrder.removeAll { $0 == draft.incident.id }
            Self.incidentsWithSpillFiles.remove(draft.incident.id)
            Self.spillSummaryByIncident.removeValue(forKey: draft.incident.id)
            Self.scheduleRemoveUnprotectedSpillFilesAsync(for: draft.incident.id, dir: Self.spillDirectory)
        case .discardManagedByCoordinator:
            // H22-34: `discardArchivedMaterials` owns ALL disk & memory cleanup for this close;
            // do NOT launch a competing untracked removal pass here!
            break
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
        clearBusyDocumentStatus()
        validatingResourceSelectionRevision = nil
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
    }
}
