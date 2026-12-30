import SwiftUI
import AppKit
import Combine

private func feedbackText(_ key: String) -> String {
    NSLocalizedString(key, comment: "Feedback interface")
}

/// Shared draft persisted across Report an Issue close/reopen so user edits, privacy choice,
/// and tracking incident ID are preserved until explicitly discarded.
@MainActor
final class GeneralFeedbackDraftStore: ObservableObject {
    struct ArchivedDraft: Identifiable {
        var id: UUID { incident.id }
        let incident: ErrorIncident
        let notes: String
        let diagnostics: String
        let includeDiagnostics: Bool
        let notesEditRevision: UInt64
        let diagnosticsEditRevision: UInt64
        let diagnosticsContentRevision: UInt64
        let userDiagnosticsEditRevision: UInt64
        let explicitDiagnosticsChoice: Bool
        let userEditedDiagnostics: Bool
        /// True ONLY when Clear Settings History invalidated untouched generated diagnostics
        /// while this draft was archived so restoring it refreshes diagnostics cleanly (R41 F-15).
        var needsDiagnosticsRegeneration: Bool = false
        /// Monotonic archive creation order tracked independently from restore cycling so
        /// oldest-draft eviction never selects a newer displaced draft (H18-02).
        let archivedAtOrder: UInt64

        var fullReport: String {
            let header = "Incident: \(incident.id.uuidString)\n"
            return header + notes + (includeDiagnostics ? "\n\n" + diagnostics : "")
        }

        /// H31-02: True when the user explicitly edited the diagnostic text and later disabled
        /// diagnostic inclusion, so `fullReport` omits those unique edits.
        var hasExcludedUserEditedDiagnostics: Bool {
            userEditedDiagnostics
                && !includeDiagnostics
                && !diagnostics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Owner-bound Discard Draft failure record so switching/restoring to another draft B
    /// hides A's failure and retrying A preserves edits made after the original failure (H18-01, H19-06).
    struct ScopedDiscardFailure {
        let ownerIncidentID: UUID
        let capturedNotesRevision: UInt64
        let capturedDiagnosticsRevision: UInt64
        let capturedUserDiagnosticsRevision: UInt64
        let capturedMaterialRevision: UInt64
        let failureDraft: IncidentDraft
    }

    /// Per-attempt frozen report save failure with bounded memory / private spill overflow,
    /// deduplication, and frozen contextual feedback draft captured at failure time (H18-14, H19-04, H19-12, H20-05, H20-06, H22-45, H22-46).
    /// R43 Host F-01: Local-only recovery action for a displaced competing file preserved on disk
    /// when atomic replacement detects a post-approval destination change and rollback fails.
    struct PreservedConflictRecovery: Identifiable, Equatable {
        let id: UUID
        let preservedURL: URL
        let isHidden: Bool
        let defaultFilename: String
        let titleKey: String
        let guidanceKey: String
        var isSaving: Bool = false
    }

    struct FailedReportSave: Identifiable {
        let id: UUID
        let originIncidentID: UUID
        var originNotesRevision: UInt64
        var originDiagnosticsRevision: UInt64
        var originDiagnosticsContentRevision: UInt64
        var originSaveRequestID: UInt64
        var snapshot: String
        let snapshotDigestSHA256: String
        let snapshotByteSize: Int
        var spilledSnapshotURL: URL?
        var storageGeneration: UInt64 = 0
        var committedSpillGeneration: UInt64 = 0
        /// R59 H-F11: Monotonic row-level mutation revision bumped on live edits, replacements,
        /// retries, or dismissals so a clean rescan can safely rebind an unmodified disk-backed row
        /// to a digest-verified repaired sibling without overwriting intervening live changes.
        var rowSyncRevision: UInt64 = 0
        /// F-05: Monotonic async spill/verify attempt token kept distinct from actual file
        /// `storageGeneration` so verified duplicate saves never desynchronize `storageGeneration`
        /// from `committedSpillGeneration` and defeat RAM budget eviction or rescan refreshes.
        var spillAttemptToken: UInt64 = 0
        /// H28-10 & F-05: Marked `true` when duplicate verification proved the existing disk copy
        /// missing/corrupted and replacement write failed, preventing RAM eviction from discarding
        /// the sole surviving in-memory `snapshot` until a subsequent spill/verification commits.
        var hasUnrepairedBrokenSpill: Bool = false
        var metadataRevision: UInt64 = 0
        var pendingUnindexedSpillURL: URL? = nil
        var pendingUnindexedSpillGeneration: UInt64? = nil
        var isSpillWriteInFlight: Bool = false
        var defaultFilename: String
        let isArchivedOldestDraft: Bool
        let needsMaterialReassembly: Bool
        let expectedMaterialEditRevision: UInt64?
        let expectedPersistentMaterialVersionDigest: String?
        /// True when the original failed export could not capture a verified material baseline
        /// digest so Copy This Snapshot / Save Elsewhere require explicit review before combining
        /// later-read disk text (H26-14).
        let unverifiableMaterialBaseline: Bool
        let parentNotesAtFailure: String?
        let parentIncludeDiagnosticsAtFailure: Bool?
        var materialsDriftDetected: Bool
        /// Action-, generation-, and payload-bound consent for exporting a frozen report snapshot
        /// when the original parent draft is no longer available (H-03).
        struct FrozenReportExportConsent: Equatable {
            enum Action: Equatable {
                case copy
                case save
            }
            let action: Action
            let storageGeneration: UInt64
            let snapshotDigestSHA256: String
        }

        /// True when reading saved reproduction materials failed so the row exposes explicit
        /// report-only export alongside full-recovery retry (H33-03).
        var materialReadFailed: Bool = false
        /// True when startup verification detected a byte-count or SHA-256 mismatch on the
        /// declared spilled snapshot file, quarantining it with its original metadata (H-02).
        var snapshotCorrupted: Bool = false
        var frozenReportExportConsent: FrozenReportExportConsent? = nil
        var frozenReportExportReviewed: Bool {
            frozenReportExportConsent != nil
        }
        /// Digest of the changed material version observed when warning the user so a subsequent
        /// material edit between warning and approval cannot slip through unreviewed (H30-02).
        var lastReviewedMaterialVersionDigest: String? = nil
        var lastRetryErrorKey: String?
        var error: Error?
        var failureDraft: IncidentDraft
        var includeFailureDiagnostics: Bool

        init(
            id: UUID,
            originIncidentID: UUID,
            originNotesRevision: UInt64,
            originDiagnosticsRevision: UInt64,
            originDiagnosticsContentRevision: UInt64,
            originSaveRequestID: UInt64,
            snapshot: String,
            snapshotDigestSHA256: String? = nil,
            snapshotByteSize: Int? = nil,
            spilledSnapshotURL: URL? = nil,
            defaultFilename: String,
            isArchivedOldestDraft: Bool,
            needsMaterialReassembly: Bool,
            expectedMaterialEditRevision: UInt64? = nil,
            expectedPersistentMaterialVersionDigest: String? = nil,
            unverifiableMaterialBaseline: Bool = false,
            parentNotesAtFailure: String? = nil,
            parentIncludeDiagnosticsAtFailure: Bool? = nil,
            materialsDriftDetected: Bool = false,
            materialReadFailed: Bool = false,
            snapshotCorrupted: Bool = false,
            lastRetryErrorKey: String?,
            error: Error?,
            failureDraft: IncidentDraft? = nil,
            includeFailureDiagnostics: Bool? = nil
        ) {
            self.id = id
            self.originIncidentID = originIncidentID
            self.originNotesRevision = originNotesRevision
            self.originDiagnosticsRevision = originDiagnosticsRevision
            self.originDiagnosticsContentRevision = originDiagnosticsContentRevision
            self.originSaveRequestID = originSaveRequestID
            self.snapshot = snapshot
            if let digest = snapshotDigestSHA256, let size = snapshotByteSize {
                self.snapshotDigestSHA256 = digest
                self.snapshotByteSize = size
            } else {
                let utf8Data = Data(snapshot.utf8)
                self.snapshotDigestSHA256 = FeedbackAttachmentClient.digest(utf8Data)
                self.snapshotByteSize = utf8Data.count
            }
            self.spilledSnapshotURL = spilledSnapshotURL
            self.defaultFilename = defaultFilename
            self.isArchivedOldestDraft = isArchivedOldestDraft
            self.needsMaterialReassembly = needsMaterialReassembly
            self.expectedMaterialEditRevision = expectedMaterialEditRevision
            self.expectedPersistentMaterialVersionDigest = expectedPersistentMaterialVersionDigest
            self.unverifiableMaterialBaseline = unverifiableMaterialBaseline
            self.parentNotesAtFailure = parentNotesAtFailure
            self.parentIncludeDiagnosticsAtFailure = parentIncludeDiagnosticsAtFailure
            self.materialsDriftDetected = materialsDriftDetected
            self.materialReadFailed = materialReadFailed
            self.snapshotCorrupted = snapshotCorrupted
            self.lastRetryErrorKey = lastRetryErrorKey
            self.error = error
            if let failureDraft {
                self.failureDraft = failureDraft
            } else {
                // H30-12 & R44 Host F-09: Use `.fileSave`, allowlisted stage constants, and cached
                // preferences so UI failure retention never stalls on slow preference storage.
                let stage = isArchivedOldestDraft ? ErrorIncident.Stage.archiveSave : ErrorIncident.Stage.reportSave
                let captured = ErrorFeedback.capture(.fileSave, error: error, reason: .operationFailed, stage: stage, useCachedPreferences: true)
                let d = IncidentDraft(captured)
                d.includeDocument = false
                d.materialContext = nil
                d.includeDiagnostics = includeFailureDiagnostics ?? true
                self.failureDraft = d
            }
            self.includeFailureDiagnostics = includeFailureDiagnostics ?? self.failureDraft.includeDiagnostics
        }

        var inMemorySnapshotBytes: Int {
            snapshot.utf8.count
        }

        var ownerDisplayLabel: String {
            let shortID = String(originIncidentID.uuidString.prefix(8))
            return "\(defaultFilename) (\(shortID))"
        }
    }

    /// Contextual failure record captured at the exact moment clipboard copy or browser launch
    /// fails in FeedbackView, scoped to the originating report and revision so discarded or
    /// redacted reports never expose stale links or save the wrong draft (H22-45, H23-17).
    struct OperationActionFailure: Identifiable {
        let id = UUID()
        let originIncidentID: UUID
        let originNotesRevision: UInt64
        let originDiagnosticsRevision: UInt64
        let originDiagnosticsContentRevision: UInt64
        let kind: FailureKind
        let stage: String
        let messageKey: String
        let frozenReportSnapshot: String
        let fallbackURL: URL?
        let linkOmitted: Bool
        let failureDraft: IncidentDraft
        var includeDiagnostics: Bool = true

        init(
            originIncidentID: UUID,
            originNotesRevision: UInt64,
            originDiagnosticsRevision: UInt64,
            originDiagnosticsContentRevision: UInt64,
            kind: FailureKind,
            stage: String,
            messageKey: String,
            frozenReportSnapshot: String,
            fallbackURL: URL?,
            linkOmitted: Bool = false,
            failureDraft: IncidentDraft,
            includeDiagnostics: Bool = true
        ) {
            self.originIncidentID = originIncidentID
            self.originNotesRevision = originNotesRevision
            self.originDiagnosticsRevision = originDiagnosticsRevision
            self.originDiagnosticsContentRevision = originDiagnosticsContentRevision
            self.kind = kind
            self.stage = stage
            self.messageKey = messageKey
            self.frozenReportSnapshot = frozenReportSnapshot
            self.fallbackURL = fallbackURL
            self.linkOmitted = linkOmitted
            self.failureDraft = failureDraft
            self.includeDiagnostics = includeDiagnostics
        }
    }

    /// Reachable retry/report record for failed disk cleanup of an evicted/archived oldest draft
    /// so cleanup failures are never silently dropped and retry never repeats an already-completed export (H19-07, H26-03).
    struct PendingArchivedCleanupFailure: Identifiable {
        let id: UUID
        let label: String
        let failureDraft: IncidentDraft
        var includeDiagnostics: Bool
        let expectedExportedInventory: FeedbackMaterialWindow.ExportedMaterialInventory?
        let evictedDraft: ArchivedDraft?
        let inventoryChanged: Bool
        let expectedMaterialEditRevision: UInt64?
        let cleanupToken: UUID?

        init(
            id: UUID,
            label: String,
            failureDraft: IncidentDraft,
            includeDiagnostics: Bool,
            expectedExportedInventory: FeedbackMaterialWindow.ExportedMaterialInventory? = nil,
            evictedDraft: ArchivedDraft? = nil,
            inventoryChanged: Bool = false,
            expectedMaterialEditRevision: UInt64? = nil,
            cleanupToken: UUID? = nil
        ) {
            self.id = id
            self.label = label
            self.failureDraft = failureDraft
            self.includeDiagnostics = includeDiagnostics
            self.expectedExportedInventory = expectedExportedInventory
            self.evictedDraft = evictedDraft
            self.inventoryChanged = inventoryChanged
            self.expectedMaterialEditRevision = expectedMaterialEditRevision
            self.cleanupToken = cleanupToken
        }
    }

    /// Reachable retry/report record when deleting a spilled failed-report snapshot fails on disk (H24-18).
    struct PendingSpillCleanupFailure: Identifiable {
        let id = UUID()
        let url: URL
        let filename: String
        let expectedIdentity: FileIdentity?
        let failureDraft: IncidentDraft
        var includeDiagnostics: Bool
    }

    /// Contextual failure banner for failed/partial earlier-session material spill scanning (H33-15).
    struct RecoveredDraftsScanFailure: Identifiable {
        let id = UUID()
        let failureDraft: IncidentDraft
        var includeDiagnostics: Bool
    }

    /// Row-scoped contextual failure banner for timed-out or failed earlier-session material discard (H33-16, H-11, R41 F-11).
    struct RecoveredDraftDiscardFailure: Identifiable {
        var id: UUID { incidentID }
        let incidentID: UUID
        let messageKey: String
        let failureDraft: IncidentDraft
        var includeDiagnostics: Bool
        var requiresRescan: Bool = false
        var cleanupToken: UUID? = nil
    }

    /// Contextual failure banner when restoring an earlier-session saved draft's disk bytes fails (R41 F-16).
    struct RecoveredDraftLoadFailure: Identifiable {
        var id: UUID { incidentID }
        let incidentID: UUID
        let messageKey: String
        let failureDraft: IncidentDraft
        var includeDiagnostics: Bool
        var isMissingDraft: Bool = false
    }

    private struct PersistedFailedSaveRecord: Codable {
        let id: UUID
        let originIncidentID: UUID
        let originNotesRevision: UInt64
        let originDiagnosticsRevision: UInt64
        let originDiagnosticsContentRevision: UInt64
        let originSaveRequestID: UInt64
        let snapshotDigestSHA256: String
        let snapshotByteSize: Int
        let spilledFilename: String
        let storageGeneration: UInt64?
        let metadataRevision: UInt64?
        let defaultFilename: String
        let isArchivedOldestDraft: Bool
        let needsMaterialReassembly: Bool
        let expectedMaterialEditRevision: UInt64?
        let expectedPersistentMaterialVersionDigest: String?
        let unverifiableMaterialBaseline: Bool
        let parentNotesAtFailure: String?
        let parentIncludeDiagnosticsAtFailure: Bool?
        let materialsDriftDetected: Bool
        let materialReadFailed: Bool
        let snapshotCorrupted: Bool
        let lastRetryErrorKey: String?
        let includeFailureDiagnostics: Bool
        let isOverflow: Bool
        /// Persisted safe original failure incident so restoring a failed save on launch does not
        /// capture or record a brand-new error event in ErrorFeedback history (H25-15).
        let persistedIncident: ErrorIncident?

        var effectiveStorageGeneration: UInt64 {
            if let storageGeneration { return storageGeneration }
            if let range = spilledFilename.range(of: "-g", options: .backwards),
               spilledFilename.hasSuffix(".md") {
                let end = spilledFilename.index(spilledFilename.endIndex, offsetBy: -3)
                if range.upperBound < end, let parsed = UInt64(spilledFilename[range.upperBound..<end]) {
                    return parsed
                }
            }
            return 0
        }

        var effectiveMetadataRevision: UInt64 {
            metadataRevision ?? 0
        }

        func applyingMetadata(from newer: PersistedFailedSaveRecord) -> PersistedFailedSaveRecord {
            PersistedFailedSaveRecord(
                id: id,
                originIncidentID: originIncidentID,
                originNotesRevision: originNotesRevision,
                originDiagnosticsRevision: originDiagnosticsRevision,
                originDiagnosticsContentRevision: originDiagnosticsContentRevision,
                originSaveRequestID: newer.originSaveRequestID,
                snapshotDigestSHA256: snapshotDigestSHA256,
                snapshotByteSize: snapshotByteSize,
                spilledFilename: spilledFilename,
                storageGeneration: effectiveStorageGeneration,
                metadataRevision: max(effectiveMetadataRevision, newer.effectiveMetadataRevision),
                defaultFilename: newer.defaultFilename,
                isArchivedOldestDraft: isArchivedOldestDraft,
                needsMaterialReassembly: needsMaterialReassembly,
                expectedMaterialEditRevision: expectedMaterialEditRevision,
                expectedPersistentMaterialVersionDigest: expectedPersistentMaterialVersionDigest,
                unverifiableMaterialBaseline: unverifiableMaterialBaseline,
                parentNotesAtFailure: parentNotesAtFailure ?? newer.parentNotesAtFailure,
                parentIncludeDiagnosticsAtFailure: parentIncludeDiagnosticsAtFailure ?? newer.parentIncludeDiagnosticsAtFailure,
                materialsDriftDetected: newer.materialsDriftDetected,
                materialReadFailed: newer.materialReadFailed,
                snapshotCorrupted: snapshotCorrupted || newer.snapshotCorrupted,
                lastRetryErrorKey: newer.lastRetryErrorKey,
                includeFailureDiagnostics: newer.includeFailureDiagnostics,
                isOverflow: newer.isOverflow,
                persistedIncident: newer.persistedIncident ?? persistedIncident
            )
        }

        func applyingConsentOverlay(includeFailureDiagnostics: Bool, metadataRevision: UInt64) -> PersistedFailedSaveRecord {
            PersistedFailedSaveRecord(
                id: id,
                originIncidentID: originIncidentID,
                originNotesRevision: originNotesRevision,
                originDiagnosticsRevision: originDiagnosticsRevision,
                originDiagnosticsContentRevision: originDiagnosticsContentRevision,
                originSaveRequestID: originSaveRequestID,
                snapshotDigestSHA256: snapshotDigestSHA256,
                snapshotByteSize: snapshotByteSize,
                spilledFilename: spilledFilename,
                storageGeneration: effectiveStorageGeneration,
                metadataRevision: max(effectiveMetadataRevision, metadataRevision),
                defaultFilename: defaultFilename,
                isArchivedOldestDraft: isArchivedOldestDraft,
                needsMaterialReassembly: needsMaterialReassembly,
                expectedMaterialEditRevision: expectedMaterialEditRevision,
                expectedPersistentMaterialVersionDigest: expectedPersistentMaterialVersionDigest,
                unverifiableMaterialBaseline: unverifiableMaterialBaseline,
                parentNotesAtFailure: parentNotesAtFailure,
                parentIncludeDiagnosticsAtFailure: parentIncludeDiagnosticsAtFailure,
                materialsDriftDetected: materialsDriftDetected,
                materialReadFailed: materialReadFailed,
                snapshotCorrupted: snapshotCorrupted,
                lastRetryErrorKey: lastRetryErrorKey,
                includeFailureDiagnostics: includeFailureDiagnostics,
                isOverflow: isOverflow,
                persistedIncident: persistedIncident
            )
        }

        func clearingCorrupted(warningKey: String) -> PersistedFailedSaveRecord {
            PersistedFailedSaveRecord(
                id: id,
                originIncidentID: originIncidentID,
                originNotesRevision: originNotesRevision,
                originDiagnosticsRevision: originDiagnosticsRevision,
                originDiagnosticsContentRevision: originDiagnosticsContentRevision,
                originSaveRequestID: originSaveRequestID,
                snapshotDigestSHA256: snapshotDigestSHA256,
                snapshotByteSize: snapshotByteSize,
                spilledFilename: spilledFilename,
                storageGeneration: storageGeneration,
                metadataRevision: metadataRevision,
                defaultFilename: defaultFilename,
                isArchivedOldestDraft: isArchivedOldestDraft,
                needsMaterialReassembly: needsMaterialReassembly,
                expectedMaterialEditRevision: expectedMaterialEditRevision,
                expectedPersistentMaterialVersionDigest: expectedPersistentMaterialVersionDigest,
                unverifiableMaterialBaseline: unverifiableMaterialBaseline,
                parentNotesAtFailure: parentNotesAtFailure,
                parentIncludeDiagnosticsAtFailure: parentIncludeDiagnosticsAtFailure,
                materialsDriftDetected: materialsDriftDetected,
                materialReadFailed: materialReadFailed,
                snapshotCorrupted: false,
                lastRetryErrorKey: lastRetryErrorKey == warningKey ? nil : lastRetryErrorKey,
                includeFailureDiagnostics: includeFailureDiagnostics,
                isOverflow: isOverflow,
                persistedIncident: persistedIncident
            )
        }

        /// Repairs mismatched filename/generation fields ONLY after verifying candidate bytes
        /// against `snapshotByteSize` and `snapshotDigestSHA256` (R41 F-02).
        func withRepairedStorage(filename: String, generation: UInt64) -> PersistedFailedSaveRecord {
            PersistedFailedSaveRecord(
                id: id,
                originIncidentID: originIncidentID,
                originNotesRevision: originNotesRevision,
                originDiagnosticsRevision: originDiagnosticsRevision,
                originDiagnosticsContentRevision: originDiagnosticsContentRevision,
                originSaveRequestID: originSaveRequestID,
                snapshotDigestSHA256: snapshotDigestSHA256,
                snapshotByteSize: snapshotByteSize,
                spilledFilename: filename,
                storageGeneration: generation,
                metadataRevision: metadataRevision,
                defaultFilename: defaultFilename,
                isArchivedOldestDraft: isArchivedOldestDraft,
                needsMaterialReassembly: needsMaterialReassembly,
                expectedMaterialEditRevision: expectedMaterialEditRevision,
                expectedPersistentMaterialVersionDigest: expectedPersistentMaterialVersionDigest,
                unverifiableMaterialBaseline: unverifiableMaterialBaseline,
                parentNotesAtFailure: parentNotesAtFailure,
                parentIncludeDiagnosticsAtFailure: parentIncludeDiagnosticsAtFailure,
                materialsDriftDetected: materialsDriftDetected,
                materialReadFailed: materialReadFailed,
                snapshotCorrupted: false,
                lastRetryErrorKey: lastRetryErrorKey,
                includeFailureDiagnostics: includeFailureDiagnostics,
                isOverflow: isOverflow,
                persistedIncident: persistedIncident
            )
        }

        func markingCorrupted(warningKey: String) -> PersistedFailedSaveRecord {
            PersistedFailedSaveRecord(
                id: id,
                originIncidentID: originIncidentID,
                originNotesRevision: originNotesRevision,
                originDiagnosticsRevision: originDiagnosticsRevision,
                originDiagnosticsContentRevision: originDiagnosticsContentRevision,
                originSaveRequestID: originSaveRequestID,
                snapshotDigestSHA256: snapshotDigestSHA256,
                snapshotByteSize: snapshotByteSize,
                spilledFilename: spilledFilename,
                storageGeneration: storageGeneration,
                metadataRevision: metadataRevision,
                defaultFilename: defaultFilename,
                isArchivedOldestDraft: isArchivedOldestDraft,
                needsMaterialReassembly: needsMaterialReassembly,
                expectedMaterialEditRevision: expectedMaterialEditRevision,
                expectedPersistentMaterialVersionDigest: expectedPersistentMaterialVersionDigest,
                unverifiableMaterialBaseline: unverifiableMaterialBaseline,
                parentNotesAtFailure: parentNotesAtFailure,
                parentIncludeDiagnosticsAtFailure: parentIncludeDiagnosticsAtFailure,
                materialsDriftDetected: materialsDriftDetected,
                materialReadFailed: materialReadFailed,
                snapshotCorrupted: true,
                lastRetryErrorKey: warningKey,
                includeFailureDiagnostics: includeFailureDiagnostics,
                isOverflow: isOverflow,
                persistedIncident: persistedIncident
            )
        }

        func strippingInlineParentNotes() -> PersistedFailedSaveRecord {
            PersistedFailedSaveRecord(
                id: id,
                originIncidentID: originIncidentID,
                originNotesRevision: originNotesRevision,
                originDiagnosticsRevision: originDiagnosticsRevision,
                originDiagnosticsContentRevision: originDiagnosticsContentRevision,
                originSaveRequestID: originSaveRequestID,
                snapshotDigestSHA256: snapshotDigestSHA256,
                snapshotByteSize: snapshotByteSize,
                spilledFilename: spilledFilename,
                storageGeneration: storageGeneration,
                metadataRevision: metadataRevision,
                defaultFilename: defaultFilename,
                isArchivedOldestDraft: isArchivedOldestDraft,
                needsMaterialReassembly: needsMaterialReassembly,
                expectedMaterialEditRevision: expectedMaterialEditRevision,
                expectedPersistentMaterialVersionDigest: expectedPersistentMaterialVersionDigest,
                unverifiableMaterialBaseline: unverifiableMaterialBaseline,
                parentNotesAtFailure: nil,
                parentIncludeDiagnosticsAtFailure: parentIncludeDiagnosticsAtFailure,
                materialsDriftDetected: materialsDriftDetected,
                materialReadFailed: materialReadFailed,
                snapshotCorrupted: snapshotCorrupted,
                lastRetryErrorKey: lastRetryErrorKey,
                includeFailureDiagnostics: includeFailureDiagnostics,
                isOverflow: isOverflow,
                persistedIncident: persistedIncident
            )
        }

        init(
            id: UUID,
            originIncidentID: UUID,
            originNotesRevision: UInt64,
            originDiagnosticsRevision: UInt64,
            originDiagnosticsContentRevision: UInt64,
            originSaveRequestID: UInt64,
            snapshotDigestSHA256: String,
            snapshotByteSize: Int,
            spilledFilename: String,
            storageGeneration: UInt64? = nil,
            metadataRevision: UInt64? = nil,
            defaultFilename: String,
            isArchivedOldestDraft: Bool,
            needsMaterialReassembly: Bool,
            expectedMaterialEditRevision: UInt64?,
            expectedPersistentMaterialVersionDigest: String?,
            unverifiableMaterialBaseline: Bool = false,
            parentNotesAtFailure: String?,
            parentIncludeDiagnosticsAtFailure: Bool?,
            materialsDriftDetected: Bool,
            materialReadFailed: Bool = false,
            snapshotCorrupted: Bool = false,
            lastRetryErrorKey: String?,
            includeFailureDiagnostics: Bool,
            isOverflow: Bool,
            persistedIncident: ErrorIncident?
        ) {
            self.id = id
            self.originIncidentID = originIncidentID
            self.originNotesRevision = originNotesRevision
            self.originDiagnosticsRevision = originDiagnosticsRevision
            self.originDiagnosticsContentRevision = originDiagnosticsContentRevision
            self.originSaveRequestID = originSaveRequestID
            self.snapshotDigestSHA256 = snapshotDigestSHA256
            self.snapshotByteSize = snapshotByteSize
            self.spilledFilename = spilledFilename
            self.storageGeneration = storageGeneration
            self.metadataRevision = metadataRevision
            self.defaultFilename = defaultFilename
            self.isArchivedOldestDraft = isArchivedOldestDraft
            self.needsMaterialReassembly = needsMaterialReassembly
            self.expectedMaterialEditRevision = expectedMaterialEditRevision
            self.expectedPersistentMaterialVersionDigest = expectedPersistentMaterialVersionDigest
            self.unverifiableMaterialBaseline = unverifiableMaterialBaseline
            self.parentNotesAtFailure = parentNotesAtFailure
            self.parentIncludeDiagnosticsAtFailure = parentIncludeDiagnosticsAtFailure
            self.materialsDriftDetected = materialsDriftDetected
            self.materialReadFailed = materialReadFailed
            self.snapshotCorrupted = snapshotCorrupted
            self.lastRetryErrorKey = lastRetryErrorKey
            self.includeFailureDiagnostics = includeFailureDiagnostics
            self.isOverflow = isOverflow
            self.persistedIncident = persistedIncident
        }

        enum CodingKeys: String, CodingKey {
            case id, originIncidentID, originNotesRevision, originDiagnosticsRevision
            case originDiagnosticsContentRevision, originSaveRequestID, snapshotDigestSHA256
            case snapshotByteSize, spilledFilename, storageGeneration, metadataRevision
            case defaultFilename, isArchivedOldestDraft
            case needsMaterialReassembly, expectedMaterialEditRevision
            case expectedPersistentMaterialVersionDigest, unverifiableMaterialBaseline
            case parentNotesAtFailure, parentIncludeDiagnosticsAtFailure, materialsDriftDetected
            case materialReadFailed, snapshotCorrupted
            case lastRetryErrorKey, includeFailureDiagnostics, isOverflow, persistedIncident
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            originIncidentID = try c.decode(UUID.self, forKey: .originIncidentID)
            originNotesRevision = try c.decode(UInt64.self, forKey: .originNotesRevision)
            originDiagnosticsRevision = try c.decode(UInt64.self, forKey: .originDiagnosticsRevision)
            originDiagnosticsContentRevision = try c.decode(UInt64.self, forKey: .originDiagnosticsContentRevision)
            originSaveRequestID = try c.decode(UInt64.self, forKey: .originSaveRequestID)
            snapshotDigestSHA256 = try c.decode(String.self, forKey: .snapshotDigestSHA256)
            snapshotByteSize = try c.decode(Int.self, forKey: .snapshotByteSize)
            spilledFilename = try c.decode(String.self, forKey: .spilledFilename)
            storageGeneration = try c.decodeIfPresent(UInt64.self, forKey: .storageGeneration)
            metadataRevision = try c.decodeIfPresent(UInt64.self, forKey: .metadataRevision)
            defaultFilename = try c.decode(String.self, forKey: .defaultFilename)
            isArchivedOldestDraft = try c.decode(Bool.self, forKey: .isArchivedOldestDraft)
            needsMaterialReassembly = try c.decode(Bool.self, forKey: .needsMaterialReassembly)
            expectedMaterialEditRevision = try c.decodeIfPresent(UInt64.self, forKey: .expectedMaterialEditRevision)
            expectedPersistentMaterialVersionDigest = try c.decodeIfPresent(String.self, forKey: .expectedPersistentMaterialVersionDigest)
            unverifiableMaterialBaseline = try c.decodeIfPresent(Bool.self, forKey: .unverifiableMaterialBaseline) ?? false
            parentNotesAtFailure = try c.decodeIfPresent(String.self, forKey: .parentNotesAtFailure)
            parentIncludeDiagnosticsAtFailure = try c.decodeIfPresent(Bool.self, forKey: .parentIncludeDiagnosticsAtFailure)
            materialsDriftDetected = try c.decode(Bool.self, forKey: .materialsDriftDetected)
            materialReadFailed = try c.decodeIfPresent(Bool.self, forKey: .materialReadFailed) ?? (needsMaterialReassembly && unverifiableMaterialBaseline)
            snapshotCorrupted = try c.decodeIfPresent(Bool.self, forKey: .snapshotCorrupted) ?? false
            lastRetryErrorKey = try c.decodeIfPresent(String.self, forKey: .lastRetryErrorKey)
            includeFailureDiagnostics = try c.decode(Bool.self, forKey: .includeFailureDiagnostics)
            isOverflow = try c.decode(Bool.self, forKey: .isOverflow)
            persistedIncident = try c.decodeIfPresent(ErrorIncident.self, forKey: .persistedIncident)
        }
    }

    /// Durable retirement tombstone for dismissed or exported spilled failed-save snapshots so a
    /// failed unlink or crash before unlink never resurrects the removed report on restart (H-17).
    private struct RetiredFailedSaveRecord: Codable, Equatable, Hashable {
        let id: UUID
        let storageGeneration: UInt64
        let spilledFilename: String
    }

    private struct PersistedFailedSaveIndex: Codable {
        let version: Int
        let entries: [PersistedFailedSaveRecord]
        let retiredEntries: [RetiredFailedSaveRecord]?

        init(version: Int, entries: [PersistedFailedSaveRecord], retiredEntries: [RetiredFailedSaveRecord]? = nil) {
            self.version = version
            self.entries = entries
            self.retiredEntries = (retiredEntries?.isEmpty == false) ? retiredEntries : nil
        }
    }

    enum DraftEvictionChoice: Equatable {
        case saveAndDiscardOldest
        case discardOldest
        case cancel
    }

    static let maxPreviousDraftCount = 10

    static let shared = GeneralFeedbackDraftStore()
    private let languagePreferenceProvider: () -> String?
    private var isRestoringOrResetting = false

    @Published var includeDiagnostics = true {
        didSet {
            if !isRestoringOrResetting && oldValue != includeDiagnostics {
                diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: trackingIncident.id)
                explicitDiagnosticsChoice = true
                if localEditsDuringRecoveryByID[trackingIncident.id] != nil {
                    localEditsDuringRecoveryByID[trackingIncident.id]?.editedDiagnosticsToggle = true
                }
                FeedbackMaterialWindow.recordLiveSessionDiagnosticsToggle(
                    for: trackingIncident.id,
                    includeDiagnostics: includeDiagnostics,
                    revision: diagnosticsEditRevision
                )
                retireStaleBrowserActionFailureIfNeeded()
                // F-10: When explicitly turning diagnostics back on for a restored general draft
                // whose generated diagnostics were omitted and never user-edited, initialize them,
                // advance content revision, and synchronize any open materials window!
                if includeDiagnostics && !userEditedDiagnostics && diagnostics.isEmpty && !hasInitializedDiagnostics {
                    regenerateDiagnosticsIfNeededAfterRecovery(for: trackingIncident.id, advanceContentRevision: true)
                } else {
                    notifyOpenMaterialsWindow()
                }
            }
        }
    }
    @Published var trackingIncident: ErrorIncident
    @Published var notes = "" {
        didSet {
            // H22-37: Compare exact UTF-8 bytes so NFC/NFD edits advance revision cleanly.
            if !isRestoringOrResetting && !oldValue.utf8.elementsEqual(notes.utf8) {
                notesEditRevision = ErrorFeedback.nextEditRevision(for: trackingIncident.id)
                if localEditsDuringRecoveryByID[trackingIncident.id] != nil {
                    localEditsDuringRecoveryByID[trackingIncident.id]?.editedNotes = true
                }
                retireStaleBrowserActionFailureIfNeeded()
                notifyOpenMaterialsWindow()
            }
        }
    }
    @Published var diagnostics = "" {
        didSet {
            // H22-37, H32-02: Compare exact UTF-8 bytes so NFC/NFD edits advance revision cleanly,
            // and record every non-programmatic edit even when `hasInitializedDiagnostics` was false
            // (for example immediately after `restoreRecoveredUnsentDraft` in an already-open window).
            if !isRestoringOrResetting && !isApplyingGeneratedDiagnostics && !oldValue.utf8.elementsEqual(diagnostics.utf8) {
                hasInitializedDiagnostics = true
                userEditedDiagnostics = true
                userDiagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: trackingIncident.id)
                diagnosticsContentRevision = userDiagnosticsEditRevision
                if localEditsDuringRecoveryByID[trackingIncident.id] != nil {
                    localEditsDuringRecoveryByID[trackingIncident.id]?.editedDiagnosticsContent = true
                }
                retireStaleBrowserActionFailureIfNeeded()
                notifyOpenMaterialsWindow()
            }
        }
    }
    @Published var status = ""
    @Published private(set) var statusKey: String? = nil
    @Published private(set) var settingsHistoryClearFailure: IncidentDraft? = nil
    @Published private(set) var preservedConflictRecoveries: [PreservedConflictRecovery] = []
    /// R43 Host F-01: Test hooks for preserved displaced-file recovery actions in FeedbackView.
    static var preservedConflictDestinationProviderForTesting: (() -> URL?)?
    static var preservedConflictRevealHandlerForTesting: ((URL) -> Void)?

    /// Records a local-only Save/Reveal Preserved Copy recovery action when atomic report
    /// publication throws `DestinationPublicationError.destinationChangedPreservingFile` (R43 Host F-01).
    func recordPreservedConflictIfNeeded(from error: Error?, defaultFilename: String) {
        guard let pubErr = error as? DestinationPublicationError,
              let preservedURL = pubErr.preservedConflictFileURL else { return }
        let isHidden = pubErr.isPreservedConflictHidden
        let normalized = preservedURL.standardizedFileURL
        let titleKey = isHidden ? "Save Preserved Copy…" : "Reveal Preserved Copy"
        let guidanceKey = isHidden
            ? "Another save changed the destination during export. The other saved file was preserved locally in a hidden temporary file. Save a visible copy so you do not lose it."
            : "Another save changed the destination during export. The other saved file was preserved alongside it."
        if let existingIdx = preservedConflictRecoveries.firstIndex(where: { $0.preservedURL.standardizedFileURL == normalized }) {
            let wasSaving = preservedConflictRecoveries[existingIdx].isSaving
            preservedConflictRecoveries[existingIdx] = PreservedConflictRecovery(
                id: preservedConflictRecoveries[existingIdx].id,
                preservedURL: preservedURL,
                isHidden: isHidden,
                defaultFilename: "Preserved-\(defaultFilename)",
                titleKey: titleKey,
                guidanceKey: guidanceKey,
                isSaving: wasSaving
            )
            return
        }
        preservedConflictRecoveries.insert(
            PreservedConflictRecovery(
                id: UUID(),
                preservedURL: preservedURL,
                isHidden: isHidden,
                defaultFilename: "Preserved-\(defaultFilename)",
                titleKey: titleKey,
                guidanceKey: guidanceKey
            ),
            at: 0
        )
    }

    func performPreservedConflictRecovery(
        _ id: UUID,
        destinationProvider: (() -> URL?)? = nil,
        revealHandler: ((URL) -> Void)? = nil,
        completion: ((Result<URL, Error>) -> Void)? = nil
    ) {
        guard let idx = preservedConflictRecoveries.firstIndex(where: { $0.id == id }) else { return }
        let entry = preservedConflictRecoveries[idx]
        guard !entry.isSaving else { return }
        let reveal = revealHandler ?? Self.preservedConflictRevealHandlerForTesting ?? { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        if !entry.isHidden {
            reveal(entry.preservedURL)
            completion?(.success(entry.preservedURL))
            return
        }
        let chosenURL: URL?
        if let provider = destinationProvider ?? Self.preservedConflictDestinationProviderForTesting {
            chosenURL = provider()
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = entry.defaultFilename
            panel.allowedFileTypes = ["md"]
            chosenURL = (panel.runModal() == .OK) ? panel.url : nil
        }
        guard let target = chosenURL else { return }
        preservedConflictRecoveries[idx].isSaving = true
        let preservedURL = entry.preservedURL
        // R45 Host F-08: Register confirmed preserved-copy write with the quit gate before
        // dispatching async I/O so quitting waits for relocation/streaming to settle.
        let writeTicket = DestinationPublicationQueue.shared.beginExternalConfirmedWrite()
        PrivateFileWriter.savePreservedConflictFileAsync(from: preservedURL, to: target) { [weak self] result in
            let succeeded: Bool = {
                if case .success = result { return true }
                return false
            }()
            Task { @MainActor [weak self] in
                defer {
                    DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: succeeded)
                }
                guard let self else {
                    if case .failure = result {
                        reveal(preservedURL)
                    }
                    completion?(result.map { target })
                    return
                }
                if let currentIdx = self.preservedConflictRecoveries.firstIndex(where: { $0.id == id }) {
                    self.preservedConflictRecoveries[currentIdx].isSaving = false
                    switch result {
                    case .success:
                        self.preservedConflictRecoveries.remove(at: currentIdx)
                    case .failure:
                        reveal(preservedURL)
                    }
                } else if case .failure = result {
                    // R45 Host F-09: Even if the row disappeared for any reason before completion,
                    // still deliver the reveal fallback using the captured preserved URL.
                    reveal(preservedURL)
                }
                completion?(result.map { target })
            }
        }
    }

    func dismissPreservedConflictRecovery(_ id: UUID) {
        // R45 Host F-09: Never allow dismissing a preserved-conflict row while its copy is in flight.
        guard let idx = preservedConflictRecoveries.firstIndex(where: { $0.id == id }),
              !preservedConflictRecoveries[idx].isSaving else {
            return
        }
        preservedConflictRecoveries.remove(at: idx)
    }
    @Published var includeClearFailureDiagnostics = true {
        didSet {
            settingsHistoryClearFailure?.includeDiagnostics = includeClearFailureDiagnostics
        }
    }
    /// Tracks active asynchronous `Discard Draft` cleanup so editors/actions cannot mutate or
    /// archive the outgoing draft while spill removal is in flight (H17-03), and retains owner-bound
    /// contextual failure records keyed by incident UUID so switching drafts never exposes or
    /// retries A's failure against B (H17-44, H18-01).
    @Published private(set) var isDiscardingDraft = false
    /// R42 Host F-06: Exact incident UUID currently being discarded so discarding report B never
    /// blocks adopting a completed recovery read for archived report A.
    private var discardingIncidentID: UUID? = nil
    @Published private var discardFailuresByIncidentID: [UUID: ScopedDiscardFailure] = [:]
    var discardMaterialsFailure: IncidentDraft? {
        discardFailuresByIncidentID[trackingIncident.id]?.failureDraft
    }
    var activeDiscardMaterialsFailureOwnerID: UUID? {
        discardFailuresByIncidentID[trackingIncident.id]?.ownerIncidentID
    }
    @Published var includeDiscardFailureDiagnostics = true {
        didSet {
            discardFailuresByIncidentID[trackingIncident.id]?.failureDraft.includeDiagnostics = includeDiscardFailureDiagnostics
        }
    }
    /// Non-recursive per-attempt failed save notices holding bounded frozen report snapshots (H18-14, H22-46).
    @Published var failedReportSaves: [FailedReportSave] = []
    /// Overflow queue retaining unrecovered failed save snapshots beyond the 8 visible rows so
    /// the 9th failed save NEVER silently drops an unrecovered snapshot (H20-06, H22-46).
    @Published private(set) var overflowFailedReportSaves: [FailedReportSave] = []
    /// Combined view of all retained failed report save snapshots (older overflow + active visible).
    var allFailedReportSaves: [FailedReportSave] {
        overflowFailedReportSaves + failedReportSaves
    }
    /// Total in-memory UTF-8 bytes currently held across failed report save snapshots (H22-46).
    var totalFailedReportSaveInMemoryBytes: Int {
        allFailedReportSaves.reduce(0) { $0 + $1.inMemorySnapshotBytes }
    }
    /// Incident-bound disk cleanup failures from archived/evicted oldest drafts (H19-07).
    @Published var archivedMaterialCleanupFailures: [PendingArchivedCleanupFailure] = []
    /// Dismissed evicted cleanup jobs retained for reachable targeted retry without stranding quit (H22-43).
    @Published private(set) var dismissedArchivedCleanupFailures: [PendingArchivedCleanupFailure] = []
    /// Surfaceable cleanup failures when deleting a spilled failed-report file fails (H24-18).
    @Published var failedSpillCleanupFailures: [PendingSpillCleanupFailure] = []
    enum FailedSaveInventoryFailureKind: Equatable {
        case corruptIndex
        case lockTimeout
        case readFailure
    }

    struct FailedSaveInventoryFailure: Equatable {
        let kind: FailedSaveInventoryFailureKind
        let messageKey: String
        let failureDraft: IncidentDraft
        var includeDiagnostics: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.kind == rhs.kind
                && lhs.messageKey == rhs.messageKey
                && lhs.failureDraft.incident.id == rhs.failureDraft.incident.id
                && lhs.includeDiagnostics == rhs.includeDiagnostics
        }
    }

    /// True when launch reconciliation encountered an unreadable recovery index or transiently
    /// unreadable failed-save payload, preserving unresolved records and surfacing retry (H26-06).
    @Published private(set) var hasIncompleteFailedSaveInventory: Bool = false
    /// H-05: Contextual incident and guidance preserved when failed-save inventory scanning fails
    /// (corrupt index, lock timeout, or transient read failure).
    @Published private(set) var failedSaveInventoryFailure: FailedSaveInventoryFailure? = nil
    /// Test hook intercepting "Reveal Saved Reports Folder" without opening Finder.
    var revealFailedSavesFolderForTesting: ((URL) -> Void)? = nil
    /// Test seam returning success/failure for `NSWorkspace.shared.open(dir)` (R53 Host F-04).
    var openFailedSavesFolderHandlerForTesting: ((URL) -> Bool)? = nil
    /// Test seam intercepting path-copy recovery when Finder reveal fails (R53 Host F-04).
    var copyFailedSavesFolderPathForTesting: ((URL) -> Bool)? = nil
    /// True when launch reconciliation detected and quarantined a damaged/truncated declared
    /// failed-save snapshot file (H-02).
    @Published private(set) var hasCorruptedFailedSaveWarning: Bool = false
    /// Test hook generating fresh base diagnostics when restoring a notes-only recovered draft
    /// with diagnostics enabled (H-20).
    var recoveredDiagnosticsGeneratorForTesting: (() -> String)? = nil
    /// Unreadable persisted records retained across subsequent saves/dismissals so healthy relaunch
    /// never deletes payloads that failed transiently on an earlier read (H26-06).
    private var retainedUnreadablePersistedRecords: [UUID: PersistedFailedSaveRecord] = [:]
    /// Explicitly resolved/dismissed failed-save IDs merged as removals during locked index commits (H26-07).
    private var pendingExplicitlyRemovedFailedSaveIDs: Set<UUID> = []
    /// Pending retirement tombstones for removed spilled failed-save snapshots awaiting verified unlink (H-17).
    private var pendingRetiredFailedSaveRecords: [RetiredFailedSaveRecord] = []
    /// Monotonic failed-save mutation epoch & per-ID removal epochs so an in-flight recovery rescan
    /// never revives a row dismissed while the scan was still reading disk payloads (H27-08).
    private var failedSaveMutationEpoch: UInt64 = 0
    private var removedFailedSaveEpochByID: [UUID: UInt64] = [:]
    /// Thread-safe coordination state shared between MainActor and `failedSaveSpillIOQueue` for
    /// unpublished payloads (`H27-05`) and latest consent overlays (`H27-06`, `H27-07`).
    private nonisolated let spillCoordinatorLock = NSLock()
    private struct PendingSpillOwnershipMarker: Codable {
        let version: Int
        let id: UUID
        let spilledFilename: String
        let storageGeneration: UInt64
        let snapshotByteSize: Int
        let snapshotDigestSHA256: String
        let ownerPID: Int32
        /// Full recovery metadata persisted alongside the ownership marker so an interrupted save
        /// before first index publication can be promoted directly into the index on clean restart (H29-03).
        let record: PersistedFailedSaveRecord?

        init(
            version: Int,
            id: UUID,
            spilledFilename: String,
            storageGeneration: UInt64,
            snapshotByteSize: Int,
            snapshotDigestSHA256: String,
            ownerPID: Int32,
            record: PersistedFailedSaveRecord? = nil
        ) {
            self.version = version
            self.id = id
            self.spilledFilename = spilledFilename
            self.storageGeneration = storageGeneration
            self.snapshotByteSize = snapshotByteSize
            self.snapshotDigestSHA256 = snapshotDigestSHA256
            self.ownerPID = ownerPID
            self.record = record
        }
    }

    private enum SpillPayloadVerification: Equatable {
        case verified
        case missing
        case corrupted
        case indeterminate
    }

    private struct PendingUnindexedEntry {
        let record: PersistedFailedSaveRecord
        let strippedRecord: PersistedFailedSaveRecord
        let fileURL: URL
        let snapshot: String
        /// R42 Host F-03: Earlier generations superseded by this pending replacement so any worker
        /// that later promotes this entry durably retires and unlinks the superseded files too.
        let supersededTargets: [(url: URL, record: RetiredFailedSaveRecord)]
    }

    private struct LocalRecoveredDraftEditFlags {
        var editedNotes: Bool = false
        var editedDiagnosticsToggle: Bool = false
        var editedDiagnosticsContent: Bool = false
    }

    private nonisolated(unsafe) var pendingUnindexedRecordsByID: [UUID: PendingUnindexedEntry] = [:]
    private nonisolated(unsafe) var latestConsentOverlayByID: [UUID: (includeFailureDiagnostics: Bool, metadataRevision: UInt64)] = [:]
    var failedSpillCleanupURLs: [URL] { failedSpillCleanupFailures.map(\.url) }
    /// Contextual copy/browser failure record preserved across draft switches & settings changes (H22-45).
    @Published var operationActionFailure: OperationActionFailure? = nil
    /// Unclaimed persisted material drafts saved on quit or spill without an active draft/upload/failed-save row (H30-01).
    @Published private(set) var recoveredUnsentDrafts: [FeedbackMaterialWindow.RecoveredSpillDraftSummary] = []
    @Published private(set) var discardingRecoveredDraftIDs: Set<UUID> = []
    /// Contextual recovery failure notice when earlier-session material scan or startup discard
    /// reconciliation fails/partially fails (H33-15).
    @Published var recoveredDraftsScanFailure: RecoveredDraftsScanFailure? = nil
    /// Row-scoped failure notices for earlier-session material discard timeouts or disk errors (H33-16).
    @Published var recoveredDraftDiscardFailures: [UUID: RecoveredDraftDiscardFailure] = [:]
    struct RecoveredDraftConflict: Equatable {
        let incidentID: UUID
        let versionCount: Int
        let hasDamagedSibling: Bool
        let messageKey: String
    }

    /// Incidents whose earlier-session saved bytes are still loading from disk (R41 F-16).
    @Published private(set) var loadingRecoveredDraftIDs: Set<UUID> = []
    /// Per-incident load failures when restoring an earlier-session saved draft fails (R41 F-16).
    @Published var recoveredDraftLoadFailures: [UUID: RecoveredDraftLoadFailure] = [:]
    /// R61 H-F09: Tracks load failures whose full alert banner was dismissed by the user while the
    /// underlying saved draft on disk STILL has not been loaded or explicitly accepted as superseded.
    /// Keeps incomplete-copy labeling, disclosures, and an accessible Retry control active.
    @Published private(set) var dismissedRecoveredDraftLoadFailures: [UUID: RecoveredDraftLoadFailure] = [:]
    /// R46 Host F-02 & F-05: Per-incident version-choice requirement when recovery discovers
    /// multiple distinct saved versions on disk so the parent report stays explicitly incomplete
    /// without spinning forever and offers a direct Resolve Drafts… action.
    @Published private(set) var recoveredDraftConflictsByID: [UUID: RecoveredDraftConflict] = [:]
    private var recoveredDraftLoadGenerationByID: [UUID: UInt64] = [:]
    /// R42 Host F-01: Tracks local edits typed after first restore across failures, retries, and
    /// draft switches so a higher on-disk revision from an earlier launch never overwrites them.
    private var localEditsDuringRecoveryByID: [UUID: LocalRecoveredDraftEditFlags] = [:]
    /// R42 Host F-07: Tracks listed recovered drafts that are expected to exist on disk so an
    /// `.empty` read reports a missing-draft failure instead of claiming "Previous draft restored."
    private var expectedPersistedRecoveryDraftIDs: Set<UUID> = []
    /// R42 Host F-08: Per-incident watchdog timers bounding parent recovered-draft reads.
    private var activeRecoveredDraftLoadWatchdogsByID: [UUID: DispatchWorkItem] = [:]
    /// R46 Host F-03: Deferred completions for `retryLoadingRecoveredDraft` calls routed through
    /// an open `FeedbackMaterialWindow`, settled once the editor's async retry finishes or times out.
    private var pendingRecoveredDraftRetryCompletionsByID: [UUID: [(Bool) -> Void]] = [:]
    /// R42 Host F-13: Per-incident diagnostics opt-out choice preserved across retry attempts.
    private var recoveredDraftFailureIncludeDiagnosticsByID: [UUID: Bool] = [:]
    /// R42 Host F-08: Injectable timeout for deterministic recovered-draft retry watchdog tests.
    static var recoveredDraftReadTimeoutForTesting: TimeInterval? = nil

    var isLoadingActiveRecoveredDraft: Bool {
        loadingRecoveredDraftIDs.contains(trackingIncident.id)
    }

    var activeRecoveredDraftLoadFailure: RecoveredDraftLoadFailure? {
        recoveredDraftLoadFailures[trackingIncident.id]
    }

    var activeDismissedRecoveredDraftLoadFailure: RecoveredDraftLoadFailure? {
        dismissedRecoveredDraftLoadFailures[trackingIncident.id]
    }

    var hasUnresolvedRecoveredDraftLoadFailure: Bool {
        activeRecoveredDraftLoadFailure != nil || activeDismissedRecoveredDraftLoadFailure != nil
    }

    var activeRecoveredDraftConflict: RecoveredDraftConflict? {
        recoveredDraftConflictsByID[trackingIncident.id]
    }

    var isAwaitingRecoveredDraftChoice: Bool {
        activeRecoveredDraftConflict != nil
    }

    var isActiveReportIncompleteFromRecovery: Bool {
        isLoadingActiveRecoveredDraft || hasUnresolvedRecoveredDraftLoadFailure || isAwaitingRecoveredDraftChoice
    }

    /// Explicit 3-way alert specification for starting a new report while the active draft is
    /// incomplete from recovery: version conflict, load failure (active or dismissed banner), or
    /// still loading from disk (R61 H-F10).
    enum IncompleteRecoveryNewReportKind: Equatable {
        case conflict
        case loadFailure
        case loading
    }

    struct IncompleteRecoveryNewReportAlertSpec: Equatable {
        let kind: IncompleteRecoveryNewReportKind
        let titleKey: String
        let messageKey: String
        let buttonTitleKeys: [String]
    }

    func incompleteRecoveryNewReportAlertSpec() -> IncompleteRecoveryNewReportAlertSpec? {
        if activeRecoveredDraftConflict != nil {
            return IncompleteRecoveryNewReportAlertSpec(
                kind: .conflict,
                titleKey: "Start a new report?",
                messageKey: "Multiple saved versions of this draft need your choice. Choose Resolve Drafts… to pick or keep both versions, or start a new report while keeping them recoverable.",
                buttonTitleKeys: ["Resolve Drafts…", "Start New Report", "Cancel"]
            )
        }
        if hasUnresolvedRecoveredDraftLoadFailure {
            return IncompleteRecoveryNewReportAlertSpec(
                kind: .loadFailure,
                titleKey: "Start a new report?",
                messageKey: "Your previous saved draft could not be loaded from disk. Start a new report while keeping it recoverable, or cancel to retry loading.",
                buttonTitleKeys: ["Start New Report", "Cancel"]
            )
        }
        if isLoadingActiveRecoveredDraft {
            return IncompleteRecoveryNewReportAlertSpec(
                kind: .loading,
                titleKey: "Start a new report?",
                messageKey: "Your previous saved draft is still loading from disk. Start a new report while keeping it recoverable, or cancel to wait for it to finish loading.",
                buttonTitleKeys: ["Start New Report", "Cancel"]
            )
        }
        return nil
    }
    private var recoveredDraftScanGeneration: UInt64 = 0
    private var activeRecoveredDiscardByIncidentID: [UUID: (attemptID: UUID, workerID: UUID?, watchdog: DispatchWorkItem)] = [:]
    /// Test hook overriding `FeedbackMaterialWindow.show(...)` when restoring an unclaimed draft (H30-01).
    var openMaterialsWindowHandlerForTesting: ((IncidentDraft) -> Void)?
    @Published private(set) var hasInitializedDiagnostics = false
    @Published private(set) var previousDrafts: [ArchivedDraft] = []
    private var userEditedDiagnostics = false
    private var isApplyingGeneratedDiagnostics = false
    private var languageCancellable: AnyCancellable?
    var notesEditRevision: UInt64 = 0
    var diagnosticsEditRevision: UInt64 = 0
    var diagnosticsContentRevision: UInt64 = 0
    /// Separate monotonic revision for manual user diagnostic edits so late auto-generated
    /// diagnostics can never masquerade as user input and defeat Discard Draft or Clear History (H18-17, H22-38).
    var userDiagnosticsEditRevision: UInt64 = 0
    var explicitDiagnosticsChoice = false
    private var latestSaveRequestID: UInt64 = 0
    private var latestCopyRequestID: UInt64 = 0
    private var latestFailedSaveRetryReqByID: [UUID: UInt64] = [:]
    private var archivedCleanupRetrySeqByIncident: [UUID: UInt64] = [:]
    private var discardOperationGeneration: UInt64 = 0
    private var activeDiscardWatchdog: DispatchWorkItem?
    private var activeDiscardContext: (
        generation: UInt64,
        incidentID: UUID,
        notesRev: UInt64,
        diagRev: UInt64,
        userDiagRev: UInt64,
        materialRev: UInt64,
        workerID: UUID?,
        onFinished: (Bool) -> Void
    )? = nil
    static var discardOperationTimeoutForTesting: TimeInterval? = nil
    private static var discardOperationTimeout: TimeInterval { max(0.02, discardOperationTimeoutForTesting ?? 10.0) }
    static var maxFailedSaveInMemoryBytesForTesting: Int? = nil
    static var maxFailedSaveIndexBytesForTesting: Int? = nil
    static var failedSaveSpillDirectoryForTesting: URL? = nil
    static var failedSaveSpillWriterForTesting: ((Data, URL) throws -> Void)? = nil
    static var failedSaveSpillReaderForTesting: ((URL) throws -> Data)? = nil
    static var failedSaveSpillRemoverForTesting: ((URL) throws -> Void)? = nil
    static var failedSaveSpillDirectoryEnumeratorForTesting: ((URL) throws -> [URL])? = nil
    static var failedSaveIndexReaderForTesting: ((URL) throws -> Data)? = nil
    static var failedSaveIndexWriterForTesting: ((Data, URL) throws -> Void)? = nil
    static var failedSavePendingMarkerWriterForTesting: ((Data, URL) throws -> Void)? = nil
    static var failedSaveLockTimeoutForTesting: TimeInterval? = nil
    /// R59 H-F14: Optional monotonic clock hook for deterministic lock-deadline testing independent of wall clock jumps.
    nonisolated(unsafe) static var failedSaveLockMonotonicClockForTesting: (() -> TimeInterval)? = nil
    static var beforeFailedSaveIndexPublishHookForTesting: ((URL) -> Void)? = nil
    static var afterFailedSaveIndexPublishBeforeVerifyHookForTesting: ((URL) -> Void)? = nil
    static var beforeReportWriteHookForTesting: ((URL) -> Void)? = nil
    private static let failedSaveSpillIOQueue = DispatchQueue(label: "com.xykong.Markdown.FailedReportSaveSpillIO", qos: .userInitiated)
    private nonisolated static let failedSaveInFlightLock = NSLock()
    private nonisolated(unsafe) static var activeInFlightSpillFilenamesByDir: [String: [String: Int]] = [:]
    private static let failedSaveIndexFilename = "failed-saves-index.json"
    private nonisolated static let supportedFailedSaveIndexVersion = 1
    private nonisolated static let maxFailedSavePendingMarkerBytes = 256 * 1024
    private nonisolated static let failedSavePendingMarkerPrefix = "failed-save-pending-"
    private static let failedCopyRetryErrorKey = "Could not copy the report. Select the text or save it instead."
    nonisolated static let corruptedSnapshotWarningKey = "This saved report snapshot appears damaged or truncated on disk. Review any remaining text carefully before copying or saving an incomplete copy."
    private static var maxFailedSaveInMemoryBytes: Int { maxFailedSaveInMemoryBytesForTesting ?? (8 * 1024 * 1024) }

    /// Single version-aware decoder shared by EVERY failed-save index read, merge, and cleanup
    /// path so newer/unknown schema versions are treated as incomplete inventory and preserved
    /// untouched rather than silently downgraded to version 1 (H-18).
    private nonisolated static func decodeValidatedFailedSaveIndex(_ data: Data) throws -> PersistedFailedSaveIndex {
        let decoded = try JSONDecoder().decode(PersistedFailedSaveIndex.self, from: data)
        guard decoded.version == supportedFailedSaveIndexVersion else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return decoded
    }

    private nonisolated static func pendingMarkerURL(for id: UUID, generation: UInt64, in dir: URL) -> URL {
        dir.appendingPathComponent("\(failedSavePendingMarkerPrefix)\(id.uuidString)-g\(generation).json")
    }

    /// Persists AND verifies the durable intent marker BEFORE publishing a failed-save payload
    /// file so an interruption after payload rename never strands an unowned payload (H33-06).
    /// Enforces `maxFailedSavePendingMarkerBytes` BEFORE writing to disk (falling back to stripped
    /// parent notes when JSON escaping inflates control characters) and unlinks any marker owned by
    /// this attempt if readback verification fails so an oversized/invalid marker never lingers (H-19).
    private nonisolated static func writePendingMarkerLocked(
        _ record: PersistedFailedSaveRecord,
        strippedFallback: PersistedFailedSaveRecord? = nil,
        in dir: URL,
        markerWriter: ((Data, URL) throws -> Void)? = nil
    ) throws {
        func encodeMarker(_ rec: PersistedFailedSaveRecord) throws -> Data {
            let marker = PendingSpillOwnershipMarker(
                version: 1,
                id: rec.id,
                spilledFilename: rec.spilledFilename,
                storageGeneration: rec.effectiveStorageGeneration,
                snapshotByteSize: rec.snapshotByteSize,
                snapshotDigestSHA256: rec.snapshotDigestSHA256,
                ownerPID: getpid(),
                record: rec
            )
            return try JSONEncoder().encode(marker)
        }
        var data = try encodeMarker(record)
        if data.count > maxFailedSavePendingMarkerBytes {
            let stripped = strippedFallback ?? record.strippingInlineParentNotes()
            data = try encodeMarker(stripped)
            guard data.count <= maxFailedSavePendingMarkerBytes else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = pendingMarkerURL(for: record.id, generation: record.effectiveStorageGeneration, in: dir)
        if let markerWriter {
            try markerWriter(data, url)
        } else {
            try PrivateFileWriter.writeAtomic(data, to: url)
        }
        do {
            let readBack = try BoundedFileReader.read(url, maxBytes: maxFailedSavePendingMarkerBytes, rejectSymlink: true)
            guard readBack == data,
                  let decoded = try? JSONDecoder().decode(PendingSpillOwnershipMarker.self, from: readBack),
                  decoded.version == 1,
                  decoded.id == record.id,
                  decoded.spilledFilename == record.spilledFilename,
                  decoded.storageGeneration == record.effectiveStorageGeneration,
                  decoded.snapshotByteSize == record.snapshotByteSize,
                  decoded.snapshotDigestSHA256 == record.snapshotDigestSHA256 else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            // H-19: Retire an invalid/oversized marker created by this attempt so it cannot poison
            // subsequent failed-report startup reconciliations.
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Validates that a failed-save index record's `id`, `spilledFilename`, and `storageGeneration`
    /// agree before any deletion or orphan sweep runs (R41 F-02).
    private nonisolated static func isValidRecordFilenameAndGeneration(
        id: UUID,
        filename: String,
        storageGeneration: UInt64?
    ) -> Bool {
        guard !filename.contains("/"),
              let parsed = parseStructuredFailedSaveFilename(filename),
              parsed.id == id else {
            return false
        }
        if let storageGeneration {
            return storageGeneration == parsed.generation
        }
        return true
    }

    /// Parses a structured failed-save payload filename (`failed-save-<UUID>-g<N>.md` or
    /// legacy `failed-save-<UUID>.md`) for orphan classification (H33-06).
    private nonisolated static func parseStructuredFailedSaveFilename(_ name: String) -> (id: UUID, generation: UInt64)? {
        guard name.hasPrefix("failed-save-"), name.hasSuffix(".md") else { return nil }
        let stem = String(name.dropFirst("failed-save-".count).dropLast(3))
        if let genRange = stem.range(of: "-g", options: .backwards) {
            let idPart = String(stem[..<genRange.lowerBound])
            let genPart = String(stem[genRange.upperBound...])
            if let uuid = UUID(uuidString: idPart), let gen = UInt64(genPart) {
                return (uuid, gen)
            }
            return nil
        }
        if let uuid = UUID(uuidString: stem) {
            return (uuid, 0)
        }
        return nil
    }

    /// Parses the leading `Incident: <UUID>` header from a candidate failed-save Markdown payload
    /// to identify well-formed unowned reports whose provenance is uncertain on startup (H33-06).
    private nonisolated static func parseWellFormedReportOriginIncidentID(from text: String) -> UUID? {
        guard text.hasPrefix("Incident: ") else { return nil }
        let firstLineEnd = text.firstIndex(of: "\n") ?? text.endIndex
        let idStr = String(text[text.index(text.startIndex, offsetBy: 10)..<firstLineEnd])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return UUID(uuidString: idStr)
    }

    /// Encodes a recovery index within `maxIndexBytes`, stripping inline parent notes on overflow
    /// and returning `nil` if the compacted index still exceeds the limit (H33-18, H-17).
    private nonisolated static func encodeBoundedFailedSaveIndex(
        _ entries: [PersistedFailedSaveRecord],
        retiredEntries: [RetiredFailedSaveRecord] = [],
        maxIndexBytes: Int
    ) -> Data? {
        if let data = try? JSONEncoder().encode(PersistedFailedSaveIndex(version: supportedFailedSaveIndexVersion, entries: entries, retiredEntries: retiredEntries)),
           data.count <= maxIndexBytes {
            return data
        }
        let stripped = entries.map { $0.strippingInlineParentNotes() }
        if let data = try? JSONEncoder().encode(PersistedFailedSaveIndex(version: supportedFailedSaveIndexVersion, entries: stripped, retiredEntries: retiredEntries)),
           data.count <= maxIndexBytes {
            return data
        }
        return nil
    }

    private nonisolated static func removePendingMarkersLocked(
        for id: UUID,
        upToGeneration maxGeneration: UInt64? = nil,
        in dir: URL
    ) {
        let prefix = "\(failedSavePendingMarkerPrefix)\(id.uuidString)-g"
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files {
            let name = file.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(".json") else { continue }
            if let maxGeneration {
                let genStart = name.index(name.startIndex, offsetBy: prefix.count)
                let genEnd = name.index(name.endIndex, offsetBy: -5)
                if let gen = UInt64(name[genStart..<genEnd]), gen > maxGeneration {
                    continue
                }
            }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Maximum valid persisted failed-save snapshot byte size (512 MiB, safely below `Int.max - 1`
    /// so `BoundedFileReader.read` never overflows on `maxBytes + 1` while supporting legitimate
    /// >32 MiB snapshots, R40 F-02).
    private nonisolated static let maxValidFailedSaveSnapshotBytes = 512 * 1024 * 1024

    private nonisolated static func validatedFailedSaveReadLimit(for expectedByteSize: Int) -> Int? {
        guard expectedByteSize >= 0, expectedByteSize <= maxValidFailedSaveSnapshotBytes else {
            return nil
        }
        return max(32 * 1024 * 1024, expectedByteSize)
    }

    /// Four-way payload classifier distinguishing verified bytes, absent files (`ENOENT`),
    /// present-but-damaged files (size/digest/UTF-8 mismatch or invalid expected byte size), and
    /// indeterminate transient I/O errors so launch recovery never deletes, re-hashes, or traps on
    /// damaged metadata/payloads (H29-01, H-02, R40 F-02).
    private nonisolated static func classifySpillPayloadOnWorker(
        at url: URL,
        expectedByteSize: Int,
        expectedDigest: String,
        reader: ((URL) throws -> Data)?
    ) -> SpillPayloadVerification {
        guard let maxAllowedBytes = validatedFailedSaveReadLimit(for: expectedByteSize) else {
            return .corrupted
        }
        do {
            let data: Data
            if let reader {
                data = try reader(url)
            } else {
                data = try BoundedFileReader.read(url, maxBytes: maxAllowedBytes, rejectSymlink: true)
            }
            if data.count == expectedByteSize
                && FeedbackAttachmentClient.digest(data) == expectedDigest
                && String(data: data, encoding: .utf8) != nil {
                return .verified
            }
            return .corrupted
        } catch {
            if isNoSuchFileError(error) {
                return .missing
            }
            return .indeterminate
        }
    }

    private nonisolated static func verifySpillPayloadOnWorker(
        at url: URL,
        expectedByteSize: Int,
        expectedDigest: String,
        reader: ((URL) throws -> Data)?
    ) -> Bool {
        classifySpillPayloadOnWorker(
            at: url,
            expectedByteSize: expectedByteSize,
            expectedDigest: expectedDigest,
            reader: reader
        ) == .verified
    }
    private static var maxFailedSaveIndexBytes: Int { maxFailedSaveIndexBytesForTesting ?? (4 * 1024 * 1024) }
    private static let maxInlineParentNotesInIndexBytes = 64 * 1024

    private nonisolated static func registerInFlightSpillFilenames(_ filenames: [String], in dir: URL) {
        guard !filenames.isEmpty else { return }
        let key = dir.standardizedFileURL.path
        failedSaveInFlightLock.lock()
        var counts = activeInFlightSpillFilenamesByDir[key] ?? [:]
        for name in filenames {
            counts[name, default: 0] += 1
        }
        activeInFlightSpillFilenamesByDir[key] = counts
        failedSaveInFlightLock.unlock()
    }

    private nonisolated static func unregisterInFlightSpillFilenames(_ filenames: [String], in dir: URL) {
        guard !filenames.isEmpty else { return }
        let key = dir.standardizedFileURL.path
        failedSaveInFlightLock.lock()
        if var counts = activeInFlightSpillFilenamesByDir[key] {
            for name in filenames {
                if let existing = counts[name] {
                    if existing <= 1 {
                        counts.removeValue(forKey: name)
                    } else {
                        counts[name] = existing - 1
                    }
                }
            }
            if counts.isEmpty {
                activeInFlightSpillFilenamesByDir.removeValue(forKey: key)
            } else {
                activeInFlightSpillFilenamesByDir[key] = counts
            }
        }
        failedSaveInFlightLock.unlock()
    }

    private nonisolated static func inFlightSpillFilenames(in dir: URL) -> Set<String> {
        let key = dir.standardizedFileURL.path
        failedSaveInFlightLock.lock()
        defer { failedSaveInFlightLock.unlock() }
        return Set(activeInFlightSpillFilenamesByDir[key]?.keys ?? [:].keys)
    }

    /// Acquires a bounded cross-process advisory lock (`O_EXLOCK | O_NONBLOCK`) coordinating
    /// failed-save spill payload publication, index reload-merge-delta, and orphan reclamation (H26-07, R59 H-F14).
    /// Uses a monotonic clock and checks the deadline on every retry including `EINTR`.
    private nonisolated static func withFailedSaveSpillLock<T>(
        in dir: URL,
        enabled: Bool,
        timeout: TimeInterval = 5.0,
        _ body: () throws -> T
    ) throws -> T {
        guard enabled else { return try body() }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = dir.appendingPathComponent(".failed-saves-index.lock")
        let clock: () -> TimeInterval = failedSaveLockMonotonicClockForTesting ?? { ProcessInfo.processInfo.systemUptime }
        let deadline = clock() + max(0.05, timeout)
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
        defer { Darwin.close(fd) }
        return try body()
    }

    /// R62 H-F09: Distinguishes an active/timed-out recovery write from a completed recovery
    /// write failure so quit/restart alerts never instruct the user to keep waiting when recovery
    /// persistence has already failed.
    struct RecoveryPersistenceFlushResult: Equatable {
        let saved: Bool
        let completedFailure: Bool
    }

    // Thread-safe termination tracking covering BOTH failed-report payload spills AND durable
    // index commits per entry and index generation so resolving/dismissing the final failed save
    // clears its quit warning while independent unresolved entries stay blocked (H25-13, H26-16).
    private final class RecoveryPersistenceTracker: @unchecked Sendable {
        let lock = NSLock()
        var activeTokens: Set<UUID> = []
        var failedEntryIDs: Set<UUID> = []
        var failedIndexGeneration: UInt64? = nil
        var nextIndexGeneration: UInt64 = 0
        var waiters: [(id: UUID, timer: DispatchSourceTimer, completion: (RecoveryPersistenceFlushResult) -> Void)] = []

        var hasFailureLocked: Bool {
            !failedEntryIDs.isEmpty || failedIndexGeneration != nil
        }
    }
    private nonisolated let recoveryPersistenceTracker = RecoveryPersistenceTracker()

    nonisolated var hasPendingRecoveryPersistence: Bool {
        let tracker = recoveryPersistenceTracker
        tracker.lock.lock()
        defer { tracker.lock.unlock() }
        return !tracker.activeTokens.isEmpty || tracker.hasFailureLocked
    }

    nonisolated var hasCompletedRecoveryPersistenceFailure: Bool {
        let tracker = recoveryPersistenceTracker
        tracker.lock.lock()
        defer { tracker.lock.unlock() }
        return tracker.activeTokens.isEmpty && tracker.hasFailureLocked
    }

    nonisolated func beginRecoveryPersistenceToken() -> UUID {
        let token = UUID()
        let tracker = recoveryPersistenceTracker
        tracker.lock.lock()
        tracker.activeTokens.insert(token)
        tracker.lock.unlock()
        return token
    }

    private nonisolated func allocateRecoveryIndexGeneration() -> UInt64 {
        let tracker = recoveryPersistenceTracker
        tracker.lock.lock()
        defer { tracker.lock.unlock() }
        tracker.nextIndexGeneration &+= 1
        return tracker.nextIndexGeneration
    }

    private nonisolated func markEntryResolvedInRecoveryTracker(_ entryID: UUID) {
        let tracker = recoveryPersistenceTracker
        tracker.lock.lock()
        tracker.failedEntryIDs.remove(entryID)
        tracker.lock.unlock()
    }

    nonisolated func endRecoveryPersistenceToken(
        _ token: UUID,
        durable: Bool,
        indexGeneration: UInt64? = nil,
        indexSaved: Bool? = nil,
        succeededEntryIDs: [UUID] = [],
        failedEntryIDs: [UUID] = []
    ) {
        let tracker = recoveryPersistenceTracker
        tracker.lock.lock()
        let removed = tracker.activeTokens.remove(token) != nil
        if removed {
            for id in succeededEntryIDs {
                tracker.failedEntryIDs.remove(id)
            }
            for id in failedEntryIDs {
                tracker.failedEntryIDs.insert(id)
            }
            if let gen = indexGeneration {
                if indexSaved == true {
                    if let failedGen = tracker.failedIndexGeneration, gen >= failedGen {
                        tracker.failedIndexGeneration = nil
                    }
                } else {
                    tracker.failedIndexGeneration = max(tracker.failedIndexGeneration ?? 0, gen)
                }
            } else if !durable {
                tracker.nextIndexGeneration &+= 1
                tracker.failedIndexGeneration = max(tracker.failedIndexGeneration ?? 0, tracker.nextIndexGeneration)
            } else if failedEntryIDs.isEmpty && tracker.activeTokens.isEmpty {
                tracker.failedIndexGeneration = nil
            }
        }
        let isEmpty = tracker.activeTokens.isEmpty
        let ok = !tracker.hasFailureLocked
        let result = RecoveryPersistenceFlushResult(saved: ok, completedFailure: !ok)
        let waitersToRun: [(id: UUID, timer: DispatchSourceTimer, completion: (RecoveryPersistenceFlushResult) -> Void)]
        if isEmpty {
            waitersToRun = tracker.waiters
            tracker.waiters.removeAll()
        } else {
            waitersToRun = []
        }
        tracker.lock.unlock()
        for waiter in waitersToRun {
            waiter.timer.cancel()
            DispatchQueue.main.async { waiter.completion(result) }
        }
    }

    nonisolated func resetRecoveryPersistenceForTesting() {
        let tracker = recoveryPersistenceTracker
        tracker.lock.lock()
        tracker.activeTokens.removeAll()
        tracker.failedEntryIDs.removeAll()
        tracker.failedIndexGeneration = nil
        tracker.nextIndexGeneration = 0
        let waitersToCancel = tracker.waiters
        tracker.waiters.removeAll()
        tracker.lock.unlock()
        for waiter in waitersToCancel { waiter.timer.cancel() }
        spillCoordinatorLock.lock()
        pendingUnindexedRecordsByID.removeAll()
        latestConsentOverlayByID.removeAll()
        spillCoordinatorLock.unlock()
    }

    nonisolated func waitForPendingRecoveryPersistenceAsync(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        waitForPendingRecoveryPersistenceDetailedAsync(timeout: timeout) { res in
            completion(res.saved)
        }
    }

    nonisolated func waitForPendingRecoveryPersistenceDetailedAsync(
        timeout: TimeInterval,
        completion: @escaping (RecoveryPersistenceFlushResult) -> Void
    ) {
        let tracker = recoveryPersistenceTracker
        tracker.lock.lock()
        if tracker.activeTokens.isEmpty {
            let ok = !tracker.hasFailureLocked
            let result = RecoveryPersistenceFlushResult(saved: ok, completedFailure: !ok)
            tracker.lock.unlock()
            DispatchQueue.main.async { completion(result) }
            return
        }
        let waiterID = UUID()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + max(0.05, timeout))
        timer.setEventHandler {
            tracker.lock.lock()
            if let idx = tracker.waiters.firstIndex(where: { $0.id == waiterID }) {
                let removed = tracker.waiters.remove(at: idx)
                tracker.lock.unlock()
                removed.timer.cancel()
                DispatchQueue.main.async {
                    removed.completion(RecoveryPersistenceFlushResult(saved: false, completedFailure: false))
                }
            } else {
                tracker.lock.unlock()
            }
        }
        tracker.waiters.append((id: waiterID, timer: timer, completion: completion))
        tracker.lock.unlock()
        timer.resume()
    }
    private static var failedSaveSpillDirectory: URL {
        if let dir = failedSaveSpillDirectoryForTesting { return dir }
        if FeedbackPanelStyle.isRunningUnderXCTest {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("flux-failed-save-spill-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        return SharedPreferenceStore.applicationSupportDirectory()
            .appendingPathComponent("FailedReportSaveSpill", isDirectory: true)
    }
    private var nextArchiveOrder: UInt64 = 0
    private var currentDraftArchiveOrder: UInt64? = nil
    private var archiveMutationGeneration: UInt64 = 0
    private(set) var diagnosticRequestGeneration: UInt64 = 0
    /// Tracks the last auto-generated diagnostic snapshot so Clear Settings History and late async
    /// Quick Look checks never overwrite manual edits—including deleting all text to `""` (H7-15, H8-26).
    var lastGeneratedDiagnostics = ""

    init(languagePreferenceProvider: @escaping () -> String? = { AppearancePreference.shared.cachedUILanguage }) {
        self.languagePreferenceProvider = languagePreferenceProvider
        // Use purely in-memory cached snapshot so opening or resetting general feedback never reads
        // preference domains synchronously on the main thread (H9-38, R51 Host F-01).
        let initialLanguage = languagePreferenceProvider()
        self.trackingIncident = ErrorIncident(
            kind: .general,
            source: .app,
            phase: .started,
            environment: DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: initialLanguage)
        )
        DiagnosticEnvironment.refreshAsync(languagePreference: initialLanguage) { _ in }
        self.languageCancellable = AppearancePreference.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshLocalizedStatus()
            }
    }

    func setManagedStatusKey(_ key: String?) {
        statusKey = key
        status = key.map(feedbackText) ?? ""
    }

    /// Re-resolves stored status localization keys immediately when UI language changes live (H12-25).
    func refreshLocalizedStatus() {
        if let key = statusKey {
            status = feedbackText(key)
        }
    }

    var localizedStatus: String {
        if let key = statusKey {
            return feedbackText(key)
        }
        return status
    }

    func dismissSettingsHistoryClearFailure() {
        settingsHistoryClearFailure = nil
        if statusKey == "Could not clear settings history on disk. Try again or check disk permissions." {
            setManagedStatusKey(nil)
        }
    }

    func dismissDiscardMaterialsFailure() {
        discardFailuresByIncidentID.removeValue(forKey: trackingIncident.id)
        if statusKey == "Could not remove saved reproduction drafts from disk. Keep this report and try again." {
            setManagedStatusKey(nil)
        }
    }

    /// Retries a failed Discard Draft ONLY when the currently active draft still matches the
    /// failure's captured owner incident ID, comparing against the ORIGINAL failure revisions
    /// (notes, diagnostics, AND materials) so post-failure edits are never silently wiped (H18-01, H19-06).
    func retryDiscardMaterialsFailure(
        expectedOwnerID: UUID? = nil,
        followUp: FeedbackFollowUpController? = nil,
        onFinished: @escaping (Bool) -> Void
    ) {
        let targetOwnerID = expectedOwnerID ?? activeDiscardMaterialsFailureOwnerID
        guard let targetOwnerID,
              trackingIncident.id == targetOwnerID,
              let scoped = discardFailuresByIncidentID[targetOwnerID],
              scoped.ownerIncidentID == trackingIncident.id else {
            onFinished(false)
            return
        }
        let currentMaterialRev = FeedbackMaterialWindow.currentMaterialEditRevision(for: targetOwnerID)
        if currentMaterialRev != scoped.capturedMaterialRevision {
            // Materials themselves changed after the first cleanup failed: require explicit fresh
            // confirmation before discarding the newer material edits (H19-06).
            let confirmed: Bool
            if let hook = confirmDiscardPostFailureEditsForTesting {
                confirmed = hook(targetOwnerID)
            } else if FeedbackPanelStyle.isRunningUnderXCTest {
                confirmed = false
            } else {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = ErrorFeedback.text("Discard saved reproduction drafts?")
                alert.informativeText = ErrorFeedback.text("This report has newer edits made after the previous cleanup failed. Discarding the draft will permanently remove those local files.")
                alert.addButton(withTitle: ErrorFeedback.text("Discard Draft"))
                alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
                confirmed = (alert.runModal() == .alertFirstButtonReturn)
            }
            guard confirmed else {
                onFinished(false)
                return
            }
        }
        discardCurrentDraft(
            followUp: followUp,
            originalBaseline: (
                notesRev: scoped.capturedNotesRevision,
                diagRev: scoped.capturedDiagnosticsRevision,
                userDiagRev: scoped.capturedUserDiagnosticsRevision,
                materialRev: scoped.capturedMaterialRevision
            ),
            onFinished: onFinished
        )
    }

    private func scheduleEvictedMaterialCleanup(
        for evictedID: UUID,
        label: String,
        expectedExportedInventory: FeedbackMaterialWindow.ExportedMaterialInventory? = nil,
        evictedDraft: ArchivedDraft? = nil,
        expectedMaterialEditRevision: UInt64? = nil
    ) {
        FeedbackMaterialWindow.discardArchivedMaterials(
            for: evictedID,
            isEvictedCleanup: true,
            expectedExportedInventory: expectedExportedInventory,
            expectedMaterialEditRevision: expectedMaterialEditRevision
        ) { [weak self] removed, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if removed {
                    self.archivedMaterialCleanupFailures.removeAll { $0.id == evictedID }
                    self.dismissedArchivedCleanupFailures.removeAll { $0.id == evictedID }
                } else {
                    let inventoryChanged = ((error as NSError?)?.userInfo["inventoryChanged"] as? Bool) == true
                    if inventoryChanged, let evictedDraft,
                       self.trackingIncident.id != evictedDraft.id,
                       !self.previousDrafts.contains(where: { $0.id == evictedDraft.id }) {
                        // H26-03: Preserve/restore the evicted oldest draft when disk materials
                        // changed after assembly so the draft stays recoverable for review!
                        self.previousDrafts.append(evictedDraft)
                    }
                    let incident = ErrorFeedback.capture(.fileRead, error: error, reason: .operationFailed, stage: "material-evict-cleanup", useCachedPreferences: true)
                    let failureDraft = IncidentDraft(incident)
                    failureDraft.includeDocument = false
                    failureDraft.materialContext = nil
                    let currentInclude = self.archivedMaterialCleanupFailures.first(where: { $0.id == evictedID })?.includeDiagnostics ?? true
                    failureDraft.includeDiagnostics = currentInclude
                    let cleanupToken = FeedbackMaterialWindow.currentCleanupFailureToken(for: evictedID)
                    let record = PendingArchivedCleanupFailure(
                        id: evictedID,
                        label: label,
                        failureDraft: failureDraft,
                        includeDiagnostics: currentInclude,
                        expectedExportedInventory: expectedExportedInventory,
                        evictedDraft: evictedDraft,
                        inventoryChanged: inventoryChanged,
                        expectedMaterialEditRevision: expectedMaterialEditRevision,
                        cleanupToken: cleanupToken
                    )
                    if let idx = self.archivedMaterialCleanupFailures.firstIndex(where: { $0.id == evictedID }) {
                        self.archivedMaterialCleanupFailures[idx] = record
                    } else {
                        self.archivedMaterialCleanupFailures.append(record)
                    }
                    self.setManagedStatusKey(
                        inventoryChanged
                            ? "Reproduction materials changed on disk after export. The draft and newer files were kept for review."
                            : "Could not remove saved reproduction drafts from disk. Keep this report and try again."
                    )
                    if let error { self.onDiscardMaterialsFailedForTesting?(error) }
                }
            }
        }
    }

    /// Retries ONLY disk cleanup for a previously evicted/archived incident without repeating
    /// any already-completed export, carrying the exported inventory into retries, versioning
    /// retries per incident, honoring live diagnostics opt-out changes made while cleanup ran,
    /// and refusing automatic retirement if the draft was restored or edited since export
    /// (H19-07, H22-47, H26-03, H28-02).
    func retryArchivedMaterialCleanup(_ evictedID: UUID, onFinished: ((Bool) -> Void)? = nil) {
        guard let existing = archivedMaterialCleanupFailures.first(where: { $0.id == evictedID }) else {
            onFinished?(false)
            return
        }
        // H28-02: Bind automatic archived cleanup strictly to archived ownership and exported
        // material/parent revisions. If the draft was restored to active OR edited since export,
        // invalidate automatic retirement and keep the live editor and edits intact!
        let restoredToActive = (trackingIncident.id == evictedID)
        let parentEditedInArchive: Bool = {
            guard let exportedDraft = existing.evictedDraft,
                  let archivedNow = previousDrafts.first(where: { $0.id == evictedID }) else {
                return false
            }
            return archivedNow.notesEditRevision != exportedDraft.notesEditRevision
                || archivedNow.diagnosticsEditRevision != exportedDraft.diagnosticsEditRevision
                || archivedNow.diagnosticsContentRevision != exportedDraft.diagnosticsContentRevision
        }()
        let materialEditedSinceExport: Bool = {
            guard let expectedMatRev = existing.expectedMaterialEditRevision else { return false }
            return FeedbackMaterialWindow.currentMaterialEditRevision(for: evictedID) != expectedMatRev
        }()
        if restoredToActive || parentEditedInArchive || materialEditedSinceExport {
            let retiringToken = existing.cleanupToken
            archivedMaterialCleanupFailures.removeAll { $0.id == evictedID }
            dismissedArchivedCleanupFailures.removeAll { $0.id == evictedID }
            // H29-10: Retire the matching cleanup marker when restoration or a newer edit
            // deliberately cancels eviction, while keeping any newer cleanup token intact!
            FeedbackMaterialWindow.acknowledgeCleanupFailureDismissed(for: evictedID, matchingToken: retiringToken)
            setManagedStatusKey("Reproduction materials changed on disk after export. The draft and newer files were kept for review.")
            onFinished?(false)
            return
        }
        let label = existing.label
        let expectedInventory = existing.expectedExportedInventory
        let evictedDraft = existing.evictedDraft
        let expectedMatRev = existing.expectedMaterialEditRevision
        archivedCleanupRetrySeqByIncident[evictedID, default: 0] &+= 1
        let capturedSeq = archivedCleanupRetrySeqByIncident[evictedID]!
        FeedbackMaterialWindow.discardArchivedMaterials(
            for: evictedID,
            isEvictedCleanup: true,
            expectedExportedInventory: expectedInventory,
            expectedMaterialEditRevision: expectedMatRev
        ) { [weak self] removed, error in
            MainActor.assumeIsolated {
                guard let self else { onFinished?(false); return }
                guard self.archivedCleanupRetrySeqByIncident[evictedID] == capturedSeq else {
                    onFinished?(false)
                    return
                }
                if removed {
                    self.archivedMaterialCleanupFailures.removeAll { $0.id == evictedID }
                    self.dismissedArchivedCleanupFailures.removeAll { $0.id == evictedID }
                    if self.statusKey == "Could not remove saved reproduction drafts from disk. Keep this report and try again."
                        || self.statusKey == "Reproduction materials changed on disk after export. The draft and newer files were kept for review." {
                        self.setManagedStatusKey(nil)
                    }
                    onFinished?(true)
                } else {
                    guard let idx = self.archivedMaterialCleanupFailures.firstIndex(where: { $0.id == evictedID }) else {
                        // Row was dismissed while cleanup ran: do not resurrect it (H22-47).
                        onFinished?(false)
                        return
                    }
                    let inventoryChanged = ((error as NSError?)?.userInfo["inventoryChanged"] as? Bool) == true
                    if inventoryChanged, let evictedDraft,
                       self.trackingIncident.id != evictedDraft.id,
                       !self.previousDrafts.contains(where: { $0.id == evictedDraft.id }) {
                        self.previousDrafts.append(evictedDraft)
                    }
                    // H22-47: Read the row's CURRENT diagnostics opt-out choice when applying failure!
                    let liveIncludeDiagnostics = self.archivedMaterialCleanupFailures[idx].includeDiagnostics
                    let incident = ErrorFeedback.capture(.fileRead, error: error, reason: .operationFailed, stage: "material-evict-cleanup", useCachedPreferences: true)
                    let failureDraft = IncidentDraft(incident)
                    failureDraft.includeDocument = false
                    failureDraft.materialContext = nil
                    failureDraft.includeDiagnostics = liveIncludeDiagnostics
                    let updated = PendingArchivedCleanupFailure(
                        id: evictedID,
                        label: label,
                        failureDraft: failureDraft,
                        includeDiagnostics: liveIncludeDiagnostics,
                        expectedExportedInventory: expectedInventory,
                        evictedDraft: evictedDraft,
                        inventoryChanged: inventoryChanged,
                        expectedMaterialEditRevision: expectedMatRev,
                        cleanupToken: FeedbackMaterialWindow.currentCleanupFailureToken(for: evictedID)
                    )
                    self.archivedMaterialCleanupFailures[idx] = updated
                    self.setManagedStatusKey(
                        inventoryChanged
                            ? "Reproduction materials changed on disk after export. The draft and newer files were kept for review."
                            : "Could not remove saved reproduction drafts from disk. Keep this report and try again."
                    )
                    if let error { self.onDiscardMaterialsFailedForTesting?(error) }
                    onFinished?(false)
                }
            }
        }
    }

    func reportArchivedMaterialCleanupFailure(_ evictedID: UUID, review: Bool) {
        guard let existing = archivedMaterialCleanupFailures.first(where: { $0.id == evictedID }) else { return }
        existing.failureDraft.includeDiagnostics = existing.includeDiagnostics
        if let handler = discardFailureReportHandlerForTesting {
            handler(existing.failureDraft, review)
            return
        }
        ErrorFeedback.report(existing.failureDraft, review: review, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    /// Hides an evicted draft's cleanup alert while retaining it in `dismissedArchivedCleanupFailures`
    /// for targeted retry AND acknowledging cleanup-only state so Quit is not stranded while
    /// unrelated dirty spills still block a clean quit (H22-43, H22-47).
    func dismissArchivedMaterialCleanupFailure(_ evictedID: UUID) {
        archivedCleanupRetrySeqByIncident[evictedID, default: 0] &+= 1
        var retiringToken: UUID? = nil
        if let idx = archivedMaterialCleanupFailures.firstIndex(where: { $0.id == evictedID }) {
            let removed = archivedMaterialCleanupFailures.remove(at: idx)
            retiringToken = removed.cleanupToken
            dismissedArchivedCleanupFailures.removeAll { $0.id == evictedID }
            dismissedArchivedCleanupFailures.append(removed)
        }
        FeedbackMaterialWindow.acknowledgeCleanupFailureDismissed(for: evictedID, matchingToken: retiringToken)
        if archivedMaterialCleanupFailures.isEmpty && statusKey == "Could not remove saved reproduction drafts from disk. Keep this report and try again." {
            setManagedStatusKey(nil)
        }
    }

    func revealDismissedArchivedCleanupFailures() {
        guard !dismissedArchivedCleanupFailures.isEmpty else { return }
        for item in dismissedArchivedCleanupFailures {
            if !archivedMaterialCleanupFailures.contains(where: { $0.id == item.id }) {
                archivedMaterialCleanupFailures.append(item)
            }
        }
        dismissedArchivedCleanupFailures.removeAll()
    }

    /// Reports the frozen Discard Draft failure draft honoring the user's current diagnostic
    /// consent toggle (H17-44).
    func reportDiscardMaterialsFailure(review: Bool) {
        guard let failureDraft = discardMaterialsFailure else { return }
        failureDraft.includeDiagnostics = includeDiscardFailureDiagnostics
        if let handler = discardFailureReportHandlerForTesting {
            handler(failureDraft, review)
            return
        }
        ErrorFeedback.report(failureDraft, review: review, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    func reportFailedReportSave(_ id: UUID, review: Bool) {
        guard let entry = findFailedReportSave(id) else { return }
        entry.failureDraft.includeDiagnostics = entry.includeFailureDiagnostics
        if let handler = discardFailureReportHandlerForTesting {
            handler(entry.failureDraft, review)
            return
        }
        ErrorFeedback.report(entry.failureDraft, review: review, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    func reportOperationActionFailure(review: Bool) {
        guard let failure = operationActionFailure else { return }
        failure.failureDraft.includeDiagnostics = failure.includeDiagnostics
        if let handler = discardFailureReportHandlerForTesting {
            handler(failure.failureDraft, review)
            return
        }
        ErrorFeedback.report(failure.failureDraft, review: review, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    func dismissOperationActionFailure() {
        operationActionFailure = nil
    }

    /// Returns the active report's scoped `operationActionFailure` ONLY when it belongs to the
    /// currently visible report AND (for `.browser` links) still matches all three current draft
    /// revisions so banner visibility and Copy Link share ONE validity predicate (H23-17, H24-21).
    var visibleOperationActionFailure: OperationActionFailure? {
        guard let failure = operationActionFailure,
              failure.originIncidentID == trackingIncident.id else {
            return nil
        }
        if failure.kind == .browser {
            guard failure.originNotesRevision == notesEditRevision,
                  failure.originDiagnosticsRevision == diagnosticsEditRevision,
                  failure.originDiagnosticsContentRevision == diagnosticsContentRevision else {
                return nil
            }
        }
        return failure
    }

    /// Retires a `.browser` action failure whenever the active draft's notes or diagnostic content/
    /// inclusion changes manually so Copy Link can never place redacted notes or diagnostics on the clipboard (H23-17).
    private func retireStaleBrowserActionFailureIfNeeded() {
        if operationActionFailure?.kind == .browser {
            operationActionFailure = nil
        }
    }

    /// Recomputes a live `.browser` fallback link when unedited generated diagnostics refresh or
    /// finish asynchronously so Copy Link never becomes a silent no-op while preserving user
    /// redactions and original incident context (H24-21).
    private func refreshBrowserActionFailureAfterGeneratedDiagnosticsIfNeeded() {
        guard let existing = operationActionFailure,
              existing.kind == .browser,
              existing.originIncidentID == trackingIncident.id else {
            return
        }
        guard existing.originNotesRevision == notesEditRevision,
              existing.originDiagnosticsRevision == diagnosticsEditRevision else {
            operationActionFailure = nil
            return
        }
        let report = includeDiagnostics ? diagnostics : nil
        let link = FeedbackIssueLink.bug(
            version: DisplayVersion.text(in: .main) ?? "unknown",
            report: report,
            description: "Incident: \(trackingIncident.id.uuidString)\n" + notes
        )
        operationActionFailure = OperationActionFailure(
            originIncidentID: existing.originIncidentID,
            originNotesRevision: notesEditRevision,
            originDiagnosticsRevision: diagnosticsEditRevision,
            originDiagnosticsContentRevision: diagnosticsContentRevision,
            kind: .browser,
            stage: existing.stage,
            messageKey: existing.messageKey,
            frozenReportSnapshot: fullReport,
            fallbackURL: link.url,
            linkOmitted: link.omitted,
            failureDraft: existing.failureDraft,
            includeDiagnostics: existing.includeDiagnostics
        )
    }

    /// Copies the prefilled GitHub URL from the active `.browser` failure banner using the exact
    /// same validity check as `visibleOperationActionFailure`, visibly reporting link-specific
    /// shortened/copied/failed status without claiming the full report was copied (H23-17, H24-21, H29-23).
    @discardableResult
    func copyOperationActionFailureLink(
        using writer: (String) -> Bool = { SafePasteboard.write($0) }
    ) -> Bool {
        guard let failure = visibleOperationActionFailure,
              failure.kind == .browser,
              let url = failure.fallbackURL else {
            return false
        }
        // Advance the shared copy request sequence BEFORE copying the URL so any delayed
        // failed-save snapshot read can never overwrite a more recently copied link (H25-16).
        latestCopyRequestID &+= 1
        if writer(url.absoluteString) {
            setManagedStatusKey(
                failure.linkOmitted
                    ? "Shortened GitHub link copied. Copy or save the full report if needed."
                    : "GitHub link copied."
            )
            return true
        } else {
            setManagedStatusKey("Could not copy the GitHub link. Copy or save the full report instead.")
            return false
        }
    }

    /// Saves the exact frozen snapshot captured by `operationActionFailure` (rather than live
    /// `fullReport`) with confirmation-time destination expectation enforcement so an external
    /// file created or modified after confirmation is never overwritten, and compares all three
    /// draft revisions plus `latestSaveRequestID` before claiming current state saved (H23-17, H24-22, H25-04).
    func saveOperationActionFailureSnapshot(
        to url: URL,
        writer: ((String, URL) throws -> Void)? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard let failure = visibleOperationActionFailure else {
            completion?(false)
            return
        }
        let snapshot = failure.frozenReportSnapshot
        let expectedBytes = Data(snapshot.utf8)
        let capturedFailureID = failure.id
        let capturedIncidentID = failure.originIncidentID
        let capturedNotesRev = failure.originNotesRevision
        let capturedDiagRev = failure.originDiagnosticsRevision
        let capturedDiagContentRev = failure.originDiagnosticsContentRevision
        let defaultFilename = url.lastPathComponent.isEmpty ? "FluxMarkdown-report.md" : url.lastPathComponent
        latestSaveRequestID &+= 1
        let saveReqID = latestSaveRequestID
        let beforeHook = Self.beforeReportWriteHookForTesting
        let replaceConfirmProvider = replaceConfirmationProviderForTesting
        let ticket = DestinationPublicationQueue.shared.reserveTicket(for: url)
        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: url) { [weak self] isSuperseded, expectation, selfPubRev, releaseQueue in
            if isSuperseded() {
                releaseQueue(.superseded, nil)
                Task { @MainActor in completion?(false) }
                return
            }
            // H30-06: Resolve `.unconfirmedExisting` through the same revision-bound replacement
            // confirmation path as normal report saves so saving over an existing file after
            // clipboard failure succeeds instead of throwing `destinationChanged`.
            let resolvedExp: DestinationExpectation
            var resolveErr: Error? = nil
            if writer == nil {
                switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                    targetURL: url,
                    expectation: expectation,
                    selfPublishedRevision: selfPubRev,
                    hostWindow: nil,
                    confirmationProvider: replaceConfirmProvider
                ) {
                case .success(let exp):
                    resolvedExp = exp
                case .failure(let err):
                    if (err as? CocoaError)?.code == .userCancelled {
                        releaseQueue(.cancelled, nil)
                        Task { @MainActor in completion?(false) }
                        return
                    }
                    resolvedExp = expectation
                    resolveErr = err
                }
                if resolveErr == nil && isSuperseded() {
                    releaseQueue(.superseded, nil)
                    Task { @MainActor in completion?(false) }
                    return
                }
            } else {
                resolvedExp = expectation
            }
            let writeResult: Result<BoundedFileReader.FileRevisionSnapshot?, Error>
            if let resolveErr {
                writeResult = .failure(resolveErr)
            } else if resolvedExp == .captureTimedOut {
                writeResult = .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            } else if let writer {
                writeResult = Result {
                    try writer(snapshot, url)
                    return PrivateFileWriter.lstatRevision(at: url)
                }
            } else {
                beforeHook?(url)
                writeResult = Result {
                    try PrivateFileWriter.writeAtomicWithExpectation(
                        expectedBytes,
                        to: url,
                        expectation: resolvedExp,
                        selfPublishedRevision: selfPubRev
                    )
                }
            }
            let writeError: Error?
            let savedRev: BoundedFileReader.FileRevisionSnapshot?
            switch writeResult {
            case .success(let rev):
                if writer == nil {
                    if let verifiedRev = Self.verifyPublishedReportRevision(at: url, expectedBytes: expectedBytes, returnedRevision: rev) {
                        writeError = nil
                        savedRev = verifiedRev
                    } else {
                        writeError = DestinationPublicationError.destinationChanged
                        savedRev = nil
                    }
                } else {
                    writeError = nil
                    savedRev = rev
                }
            case .failure(let err):
                writeError = err
                savedRev = nil
            }
            let ok = (writeError == nil)
            let precomputedDigest = ok ? nil : FeedbackAttachmentClient.digest(expectedBytes)
            let precomputedBytes = ok ? nil : expectedBytes.count
            // H25-13: Register failed-save recovery spill/index persistence BEFORE releasing the
            // publication ticket so Quit has zero gap where it could terminate before recovery is durable!
            let recoveryToken = ok ? nil : self?.beginRecoveryPersistenceToken()
            releaseQueue(ok ? .succeeded : .failed, savedRev)
            Task { @MainActor [weak self] in
                guard let self else {
                    if let recoveryToken {
                        // Store deallocated before scheduling recovery; do not leave token stranded.
                        _ = recoveryToken
                    }
                    completion?(ok)
                    return
                }
                if ok {
                    if self.operationActionFailure?.id == capturedFailureID {
                        self.operationActionFailure = nil
                    }
                    if self.trackingIncident.id == capturedIncidentID && self.latestSaveRequestID == saveReqID {
                        let revisionsUnchanged = (
                            self.notesEditRevision == capturedNotesRev
                                && self.diagnosticsEditRevision == capturedDiagRev
                                && self.diagnosticsContentRevision == capturedDiagContentRev
                        )
                        self.setManagedStatusKey(
                            revisionsUnchanged
                                ? "Report saved."
                                : "Saved an earlier snapshot of your report. Save again to include your latest edits."
                        )
                    }
                    completion?(true)
                } else {
                    self.recordPreservedConflictIfNeeded(from: writeError, defaultFilename: defaultFilename)
                    self.appendFailedReportSave(
                        FailedReportSave(
                            id: UUID(),
                            originIncidentID: capturedIncidentID,
                            originNotesRevision: capturedNotesRev,
                            originDiagnosticsRevision: capturedDiagRev,
                            originDiagnosticsContentRevision: capturedDiagContentRev,
                            originSaveRequestID: saveReqID,
                            snapshot: snapshot,
                            snapshotDigestSHA256: precomputedDigest,
                            snapshotByteSize: precomputedBytes,
                            defaultFilename: defaultFilename,
                            isArchivedOldestDraft: false,
                            needsMaterialReassembly: false,
                            lastRetryErrorKey: nil,
                            error: writeError
                        ),
                        recoveryToken: recoveryToken,
                        onSpillSettled: { completion?(false) }
                    )
                    if self.trackingIncident.id == capturedIncidentID && self.latestSaveRequestID == saveReqID {
                        self.setManagedStatusKey("Could not save the report. You can copy it instead.")
                    }
                }
            }
        }
    }

    private nonisolated static func isNoSuchFileError(_ error: Error) -> Bool {
        let ns = error as NSError
        return (ns.domain == NSCocoaErrorDomain && (ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError))
            || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT))
    }

    private func recordFailedSpillCleanupFailure(url: URL, error: Error, expectedIdentity: FileIdentity? = nil) {
        if !failedSpillCleanupFailures.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
            let capturedIdentity = expectedIdentity ?? PrivateFileWriter.lstatRevision(at: url)?.identity
            let incident = ErrorFeedback.capture(.fileSave, error: error, reason: .operationFailed, stage: ErrorIncident.Stage.failedSaveSpillCleanup, useCachedPreferences: true)
            let draft = IncidentDraft(incident)
            draft.includeDocument = false
            draft.materialContext = nil
            draft.includeDiagnostics = true
            failedSpillCleanupFailures.append(PendingSpillCleanupFailure(
                url: url,
                filename: url.lastPathComponent,
                expectedIdentity: capturedIdentity,
                failureDraft: draft,
                includeDiagnostics: true
            ))
        }
        setManagedStatusKey("Could not remove a saved report snapshot from disk. Keep this window open and try again.")
    }

    /// Deletes a stale/orphaned spill file ONLY after verifying under the spill lock that neither
    /// `failed-saves-index.json` nor pending/in-flight recovery state references that exact
    /// filename AND (when supplied) the file still matches `expectedIdentity` (H29-08, R59 H-F02).
    private func scheduleRemoveSpillFile(
        at url: URL,
        verifyUnreferencedInIndex: Bool = false,
        expectedIdentity: FileIdentity? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        let remover = Self.failedSaveSpillRemoverForTesting ?? { try FileManager.default.removeItem(at: $0) }
        let spillDir = url.deletingLastPathComponent()
        let indexURL = spillDir.appendingPathComponent(Self.failedSaveIndexFilename)
        let maxIndexBytes = Self.maxFailedSaveIndexBytes
        let customIndexReader = Self.failedSaveIndexReaderForTesting
        let lockTimeout = Self.failedSaveLockTimeoutForTesting ?? 5.0
        let useRealLock = (customIndexReader == nil)
        let targetName = url.lastPathComponent
        Self.failedSaveSpillIOQueue.async { [weak self] in
            if verifyUnreferencedInIndex {
                enum SpillDeleteVerdict {
                    case safeToDelete
                    case obsoleteRetireWithoutDeleting
                    case indeterminateKeepRetry
                }
                var verdict: SpillDeleteVerdict = .indeterminateKeepRetry
                let checkReferencedLocked: () -> Void = {
                    if Self.inFlightSpillFilenames(in: spillDir).contains(targetName) {
                        verdict = .obsoleteRetireWithoutDeleting
                        return
                    }
                    if let self {
                        self.spillCoordinatorLock.lock()
                        let inPending = self.pendingUnindexedRecordsByID.values.contains { $0.fileURL.lastPathComponent == targetName }
                        self.spillCoordinatorLock.unlock()
                        if inPending {
                            verdict = .obsoleteRetireWithoutDeleting
                            return
                        }
                    }
                    if let expectedIdentity {
                        if let liveRev = PrivateFileWriter.lstatRevision(at: url) {
                            if liveRev.identity != expectedIdentity {
                                verdict = .obsoleteRetireWithoutDeleting
                                return
                            }
                        } else if errno == ENOENT {
                            verdict = .obsoleteRetireWithoutDeleting
                            return
                        } else {
                            verdict = .indeterminateKeepRetry
                            return
                        }
                    }
                    do {
                        let rawIndex: Data
                        if let customIndexReader {
                            rawIndex = try customIndexReader(indexURL)
                            if rawIndex.count > maxIndexBytes {
                                verdict = .indeterminateKeepRetry
                                return
                            }
                        } else {
                            rawIndex = try BoundedFileReader.read(indexURL, maxBytes: maxIndexBytes, rejectSymlink: true)
                        }
                        guard let decoded = try? Self.decodeValidatedFailedSaveIndex(rawIndex) else {
                            verdict = .indeterminateKeepRetry
                            return
                        }
                        if decoded.entries.contains(where: { $0.spilledFilename == targetName }) {
                            verdict = .obsoleteRetireWithoutDeleting
                            return
                        }
                        verdict = .safeToDelete
                    } catch {
                        if Self.isNoSuchFileError(error) {
                            verdict = .safeToDelete
                        } else {
                            verdict = .indeterminateKeepRetry
                        }
                    }
                }
                if useRealLock {
                    do {
                        try Self.withFailedSaveSpillLock(in: spillDir, enabled: true, timeout: lockTimeout) {
                            checkReferencedLocked()
                            guard verdict == .safeToDelete else { return }
                            try remover(url)
                        }
                        Task { @MainActor [weak self] in
                            switch verdict {
                            case .safeToDelete, .obsoleteRetireWithoutDeleting:
                                self?.failedSpillCleanupFailures.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
                                completion?(true)
                            case .indeterminateKeepRetry:
                                completion?(false)
                            }
                        }
                    } catch {
                        if Self.isNoSuchFileError(error) {
                            Task { @MainActor [weak self] in
                                self?.failedSpillCleanupFailures.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
                                completion?(true)
                            }
                        } else {
                            Task { @MainActor [weak self] in
                                if verdict == .safeToDelete {
                                    self?.recordFailedSpillCleanupFailure(url: url, error: error, expectedIdentity: expectedIdentity)
                                }
                                completion?(false)
                            }
                        }
                    }
                    return
                } else {
                    checkReferencedLocked()
                    switch verdict {
                    case .safeToDelete:
                        break
                    case .obsoleteRetireWithoutDeleting:
                        Task { @MainActor [weak self] in
                            self?.failedSpillCleanupFailures.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
                            completion?(true)
                        }
                        return
                    case .indeterminateKeepRetry:
                        Task { @MainActor in completion?(false) }
                        return
                    }
                }
            }
            do {
                try remover(url)
                Task { @MainActor [weak self] in
                    self?.failedSpillCleanupFailures.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
                    completion?(true)
                }
            } catch {
                if Self.isNoSuchFileError(error) {
                    Task { @MainActor [weak self] in
                        self?.failedSpillCleanupFailures.removeAll { $0.url.standardizedFileURL == url.standardizedFileURL }
                        completion?(true)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.recordFailedSpillCleanupFailure(url: url, error: error, expectedIdentity: expectedIdentity)
                        completion?(false)
                    }
                }
            }
        }
    }

    func retryFailedSpillCleanup(_ id: UUID, completion: ((Bool) -> Void)? = nil) {
        guard let item = failedSpillCleanupFailures.first(where: { $0.id == id }) else {
            completion?(false)
            return
        }
        // R59 H-F02: Always revalidate deferred cleanup retries under the spill lock against the
        // live index, pending/in-flight ownership, and original file identity before unlinking.
        scheduleRemoveSpillFile(at: item.url, verifyUnreferencedInIndex: true, expectedIdentity: item.expectedIdentity) { [weak self] ok in
            if ok, let self, self.failedSpillCleanupFailures.isEmpty,
               self.statusKey == "Could not remove a saved report snapshot from disk. Keep this window open and try again." {
                self.setManagedStatusKey(nil)
            }
            completion?(ok)
        }
    }

    func reportFailedSpillCleanupFailure(_ id: UUID, review: Bool) {
        guard let item = failedSpillCleanupFailures.first(where: { $0.id == id }) else { return }
        item.failureDraft.includeDiagnostics = item.includeDiagnostics
        if let handler = discardFailureReportHandlerForTesting {
            handler(item.failureDraft, review)
            return
        }
        ErrorFeedback.report(item.failureDraft, review: review, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    func dismissFailedSpillCleanupFailure(_ id: UUID) {
        failedSpillCleanupFailures.removeAll { $0.id == id }
        if failedSpillCleanupFailures.isEmpty,
           statusKey == "Could not remove a saved report snapshot from disk. Keep this window open and try again." {
            setManagedStatusKey(nil)
        }
    }

    private func makePersistedRecord(
        for entry: FailedReportSave,
        spilledFilename: String,
        storageGenerationOverride: UInt64? = nil,
        isOverflow: Bool,
        stripOversizedParentNotes: Bool,
        snapshotCorruptedOverride: Bool? = nil
    ) -> PersistedFailedSaveRecord {
        let boundedNotes: String? = {
            guard let raw = entry.parentNotesAtFailure else { return nil }
            if stripOversizedParentNotes || raw.utf8.count > Self.maxInlineParentNotesInIndexBytes {
                return nil
            }
            return raw
        }()
        let resolvedCorrupted = snapshotCorruptedOverride ?? entry.snapshotCorrupted
        let resolvedLastRetryErrorKey: String? = (snapshotCorruptedOverride == false && entry.snapshotCorrupted)
            ? nil
            : entry.lastRetryErrorKey
        return PersistedFailedSaveRecord(
            id: entry.id,
            originIncidentID: entry.originIncidentID,
            originNotesRevision: entry.originNotesRevision,
            originDiagnosticsRevision: entry.originDiagnosticsRevision,
            originDiagnosticsContentRevision: entry.originDiagnosticsContentRevision,
            originSaveRequestID: entry.originSaveRequestID,
            snapshotDigestSHA256: entry.snapshotDigestSHA256,
            snapshotByteSize: entry.snapshotByteSize,
            spilledFilename: spilledFilename,
            storageGeneration: storageGenerationOverride ?? entry.committedSpillGeneration,
            metadataRevision: entry.metadataRevision,
            defaultFilename: entry.defaultFilename,
            isArchivedOldestDraft: entry.isArchivedOldestDraft,
            needsMaterialReassembly: entry.needsMaterialReassembly,
            expectedMaterialEditRevision: entry.expectedMaterialEditRevision,
            expectedPersistentMaterialVersionDigest: entry.expectedPersistentMaterialVersionDigest,
            unverifiableMaterialBaseline: entry.unverifiableMaterialBaseline,
            parentNotesAtFailure: boundedNotes,
            parentIncludeDiagnosticsAtFailure: entry.parentIncludeDiagnosticsAtFailure,
            materialsDriftDetected: entry.materialsDriftDetected,
            materialReadFailed: entry.materialReadFailed,
            snapshotCorrupted: resolvedCorrupted,
            lastRetryErrorKey: resolvedLastRetryErrorKey,
            includeFailureDiagnostics: entry.includeFailureDiagnostics,
            isOverflow: isOverflow,
            persistedIncident: entry.failureDraft.incident
        )
    }

    private func buildPersistedFailedSaveIndexSnapshot(
        extraSpilledFilenameByID: [UUID: String] = [:],
        stripOversizedParentNotes: Bool = false
    ) -> PersistedFailedSaveIndex {
        var records: [PersistedFailedSaveRecord] = []
        for entry in overflowFailedReportSaves {
            if let filename = extraSpilledFilenameByID[entry.id] ?? entry.spilledSnapshotURL?.lastPathComponent {
                records.append(makePersistedRecord(for: entry, spilledFilename: filename, isOverflow: true, stripOversizedParentNotes: stripOversizedParentNotes))
            } else if let pendingURL = entry.pendingUnindexedSpillURL {
                records.append(makePersistedRecord(
                    for: entry,
                    spilledFilename: pendingURL.lastPathComponent,
                    storageGenerationOverride: entry.pendingUnindexedSpillGeneration ?? entry.committedSpillGeneration,
                    isOverflow: true,
                    stripOversizedParentNotes: stripOversizedParentNotes
                ))
            }
        }
        for entry in failedReportSaves {
            if let filename = extraSpilledFilenameByID[entry.id] ?? entry.spilledSnapshotURL?.lastPathComponent {
                records.append(makePersistedRecord(for: entry, spilledFilename: filename, isOverflow: false, stripOversizedParentNotes: stripOversizedParentNotes))
            } else if let pendingURL = entry.pendingUnindexedSpillURL {
                records.append(makePersistedRecord(
                    for: entry,
                    spilledFilename: pendingURL.lastPathComponent,
                    storageGenerationOverride: entry.pendingUnindexedSpillGeneration ?? entry.committedSpillGeneration,
                    isOverflow: false,
                    stripOversizedParentNotes: stripOversizedParentNotes
                ))
            }
        }
        return PersistedFailedSaveIndex(version: 1, entries: records)
    }

    /// Reads, merges, and atomically publishes `failed-saves-index.json` under the shared cross-process
    /// lock so concurrent app instances never erase each other's entries, transiently unreadable
    /// records/indexes are preserved (`H26-06`, `H26-07`), unpublished payload writes are folded in
    /// (`H27-05`), and stale metadata updates NEVER roll back a newer repaired payload filename (`H27-06`, `H27-07`).
    @discardableResult
    private nonisolated static func mergeAndPublishIndexLocked(
        localRecords: [PersistedFailedSaveRecord],
        strippedLocalRecords: [PersistedFailedSaveRecord],
        pendingUnindexedRecords: [PersistedFailedSaveRecord] = [],
        strippedPendingUnindexedRecords: [PersistedFailedSaveRecord] = [],
        latestConsentOverlays: [UUID: (includeFailureDiagnostics: Bool, metadataRevision: UInt64)] = [:],
        retainedUnreadableRecords: [UUID: PersistedFailedSaveRecord],
        explicitlyRemovedIDs: Set<UUID>,
        additionalRetiredRecords: [RetiredFailedSaveRecord] = [],
        prunedRetiredFilenames: Set<String> = [],
        spillDir: URL,
        indexURL: URL,
        maxIndexBytes: Int,
        customIndexReader: ((URL) throws -> Data)?,
        customIndexWriter: ((Data, URL) throws -> Void)?
    ) throws -> [PersistedFailedSaveRecord] {
        var diskEntries: [PersistedFailedSaveRecord] = []
        var diskRetired: [RetiredFailedSaveRecord] = []
        do {
            let rawIndex: Data
            if let customIndexReader {
                rawIndex = try customIndexReader(indexURL)
                if rawIndex.count > maxIndexBytes {
                    throw CocoaError(.fileReadTooLarge)
                }
            } else {
                rawIndex = try BoundedFileReader.read(indexURL, maxBytes: maxIndexBytes, rejectSymlink: true)
            }
            // H-18: Enforce supported index schema version on every read/merge path.
            let decoded = try decodeValidatedFailedSaveIndex(rawIndex)
            diskEntries = decoded.entries
            diskRetired = decoded.retiredEntries ?? []
        } catch {
            if !isNoSuchFileError(error) {
                // H26-06 & H-18: Never overwrite or delete an unreadable or unsupported-version recovery index!
                throw error
            }
        }

        func mergePair(existing: PersistedFailedSaveRecord, incoming: PersistedFailedSaveRecord) -> PersistedFailedSaveRecord {
            let existingGen = existing.effectiveStorageGeneration
            let incomingGen = incoming.effectiveStorageGeneration
            if incomingGen < existingGen {
                // H27-06: Never roll back a newer committed payload/filename to an older generation!
                // Apply ONLY newer metadata fields onto the existing higher-generation payload record.
                if incoming.effectiveMetadataRevision >= existing.effectiveMetadataRevision {
                    return existing.applyingMetadata(from: incoming)
                }
                return existing
            } else if incomingGen > existingGen {
                if existing.effectiveMetadataRevision > incoming.effectiveMetadataRevision {
                    return incoming.applyingMetadata(from: existing)
                }
                return incoming
            } else {
                if incoming.effectiveMetadataRevision >= existing.effectiveMetadataRevision {
                    return incoming
                }
                return existing
            }
        }

        // H-08: Compute authoritative disk + pending retirement generations BEFORE merging so a
        // second app instance publishing its stale cached snapshot under the cross-process lock
        // can NEVER resurrect a dismissed report whose unlink failed (while newer generations win).
        var retiredGenByID: [UUID: UInt64] = [:]
        var retiredGenByFilename: [String: UInt64] = [:]
        for item in diskRetired where !prunedRetiredFilenames.contains(item.spilledFilename) {
            retiredGenByID[item.id] = max(retiredGenByID[item.id] ?? 0, item.storageGeneration)
            retiredGenByFilename[item.spilledFilename] = max(retiredGenByFilename[item.spilledFilename] ?? 0, item.storageGeneration)
        }
        for item in additionalRetiredRecords where !prunedRetiredFilenames.contains(item.spilledFilename) {
            retiredGenByID[item.id] = max(retiredGenByID[item.id] ?? 0, item.storageGeneration)
            retiredGenByFilename[item.spilledFilename] = max(retiredGenByFilename[item.spilledFilename] ?? 0, item.storageGeneration)
        }
        func isRetiredOrStale(_ rec: PersistedFailedSaveRecord) -> Bool {
            if explicitlyRemovedIDs.contains(rec.id) { return true }
            let gen = rec.effectiveStorageGeneration
            if let rGen = retiredGenByID[rec.id], gen <= rGen { return true }
            if let fGen = retiredGenByFilename[rec.spilledFilename], gen <= fGen { return true }
            return false
        }

        func buildMerged(
            _ localList: [PersistedFailedSaveRecord],
            pendingList: [PersistedFailedSaveRecord]
        ) -> [PersistedFailedSaveRecord] {
            var byID: [UUID: PersistedFailedSaveRecord] = [:]
            var orderedIDs: [UUID] = []
            func upsert(_ rec: PersistedFailedSaveRecord) {
                guard !isRetiredOrStale(rec) else { return }
                if let existing = byID[rec.id] {
                    byID[rec.id] = mergePair(existing: existing, incoming: rec)
                } else {
                    orderedIDs.append(rec.id)
                    byID[rec.id] = rec
                }
            }
            for rec in diskEntries {
                upsert(rec)
            }
            for rec in retainedUnreadableRecords.values {
                if byID[rec.id] == nil {
                    upsert(rec)
                }
            }
            for rec in pendingList {
                upsert(rec)
            }
            for rec in localList {
                upsert(rec)
            }
            return orderedIDs.compactMap { id in
                guard var rec = byID[id] else { return nil }
                if let overlay = latestConsentOverlays[id], overlay.metadataRevision >= rec.effectiveMetadataRevision {
                    rec = rec.applyingConsentOverlay(
                        includeFailureDiagnostics: overlay.includeFailureDiagnostics,
                        metadataRevision: overlay.metadataRevision
                    )
                }
                return rec
            }
        }

        let mergedEntries = buildMerged(localRecords, pendingList: pendingUnindexedRecords)
        let activeFilenames = Set(mergedEntries.map(\.spilledFilename))
        var retiredByFilename: [String: RetiredFailedSaveRecord] = [:]
        for item in diskRetired where !prunedRetiredFilenames.contains(item.spilledFilename) && !activeFilenames.contains(item.spilledFilename) {
            retiredByFilename[item.spilledFilename] = item
        }
        for item in additionalRetiredRecords where !prunedRetiredFilenames.contains(item.spilledFilename) && !activeFilenames.contains(item.spilledFilename) {
            retiredByFilename[item.spilledFilename] = item
        }
        let mergedRetired = Array(retiredByFilename.values).sorted { $0.spilledFilename < $1.spilledFilename }
        if mergedEntries.isEmpty && mergedRetired.isEmpty {
            do {
                try FileManager.default.removeItem(at: indexURL)
            } catch {
                if !isNoSuchFileError(error) {
                    throw error
                }
            }
            return []
        }

        var committedEntries = mergedEntries
        var data = try JSONEncoder().encode(PersistedFailedSaveIndex(version: supportedFailedSaveIndexVersion, entries: committedEntries, retiredEntries: mergedRetired))
        if data.count > maxIndexBytes {
            let strippedMerged = buildMerged(strippedLocalRecords, pendingList: strippedPendingUnindexedRecords)
            committedEntries = strippedMerged
            data = try JSONEncoder().encode(PersistedFailedSaveIndex(version: supportedFailedSaveIndexVersion, entries: committedEntries, retiredEntries: mergedRetired))
        }
        guard data.count <= maxIndexBytes else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.createDirectory(at: spillDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let customIndexWriter {
            try customIndexWriter(data, indexURL)
        } else {
            try PrivateFileWriter.writeAtomic(data, to: indexURL)
        }
        return committedEntries
    }

    private func persistFailedSaveIndexAsync(
        priorSpillSucceeded: Bool = true,
        retiringSpillURLAfterCommit: URL? = nil,
        retiringRecord: RetiredFailedSaveRecord? = nil,
        retiringSpillTargetsAfterCommit: [(url: URL, record: RetiredFailedSaveRecord)] = [],
        recoveryToken: UUID? = nil,
        succeededEntryIDs: [UUID] = [],
        failedEntryIDs: [UUID] = [],
        completion: (() -> Void)? = nil
    ) {
        let effectiveToken = recoveryToken ?? beginRecoveryPersistenceToken()
        let indexGeneration = allocateRecoveryIndexGeneration()
        let index = buildPersistedFailedSaveIndexSnapshot()
        let strippedFallback = buildPersistedFailedSaveIndexSnapshot(stripOversizedParentNotes: true)
        var pendingIDsFromLocal = Set<UUID>()
        var pendingSnapshotsFromMain: [UUID: String] = [:]
        for entry in allFailedReportSaves where entry.spilledSnapshotURL == nil && entry.pendingUnindexedSpillURL != nil {
            pendingIDsFromLocal.insert(entry.id)
            if !entry.snapshot.isEmpty {
                pendingSnapshotsFromMain[entry.id] = entry.snapshot
            }
        }
        let retainedUnreadable = retainedUnreadablePersistedRecords
        let removedIDs = pendingExplicitlyRemovedFailedSaveIDs
        var allRetiringTargetsByFilename: [String: (url: URL, record: RetiredFailedSaveRecord)] = [:]
        for target in retiringSpillTargetsAfterCommit {
            let name = target.record.spilledFilename
            if let existing = allRetiringTargetsByFilename[name] {
                if target.record.storageGeneration > existing.record.storageGeneration {
                    allRetiringTargetsByFilename[name] = target
                }
            } else {
                allRetiringTargetsByFilename[name] = target
            }
        }
        if let retiringSpillURLAfterCommit {
            let name = retiringSpillURLAfterCommit.lastPathComponent
            let rec = retiringRecord ?? RetiredFailedSaveRecord(
                id: UUID(),
                storageGeneration: 0,
                spilledFilename: name
            )
            if let existing = allRetiringTargetsByFilename[name] {
                if rec.storageGeneration > existing.record.storageGeneration {
                    allRetiringTargetsByFilename[name] = (retiringSpillURLAfterCommit, rec)
                }
            } else {
                allRetiringTargetsByFilename[name] = (retiringSpillURLAfterCommit, rec)
            }
        }
        let resolvedRetiringTargets = Array(allRetiringTargetsByFilename.values)
            .sorted { $0.record.spilledFilename < $1.record.spilledFilename }
        var retiredByName: [String: RetiredFailedSaveRecord] = [:]
        for rec in pendingRetiredFailedSaveRecords {
            if let existing = retiredByName[rec.spilledFilename] {
                if rec.storageGeneration > existing.storageGeneration {
                    retiredByName[rec.spilledFilename] = rec
                }
            } else {
                retiredByName[rec.spilledFilename] = rec
            }
        }
        if let retiringRecord {
            if let existing = retiredByName[retiringRecord.spilledFilename] {
                if retiringRecord.storageGeneration > existing.storageGeneration {
                    retiredByName[retiringRecord.spilledFilename] = retiringRecord
                }
            } else {
                retiredByName[retiringRecord.spilledFilename] = retiringRecord
            }
        }
        for target in resolvedRetiringTargets {
            if let existing = retiredByName[target.record.spilledFilename] {
                if target.record.storageGeneration > existing.storageGeneration {
                    retiredByName[target.record.spilledFilename] = target.record
                }
            } else {
                retiredByName[target.record.spilledFilename] = target.record
            }
        }
        let retiredRecordsToPersist = Array(retiredByName.values).sorted { $0.spilledFilename < $1.spilledFilename }
        let spillDir = Self.failedSaveSpillDirectory
        let indexURL = spillDir.appendingPathComponent(Self.failedSaveIndexFilename)
        let maxIndexBytes = Self.maxFailedSaveIndexBytes
        let customIndexReader = Self.failedSaveIndexReaderForTesting
        let customIndexWriter = Self.failedSaveIndexWriterForTesting
        let customMarkerWriter = Self.failedSavePendingMarkerWriterForTesting
        let customReader = Self.failedSaveSpillReaderForTesting
        let customRemover = Self.failedSaveSpillRemoverForTesting
        let spillWriter = Self.failedSaveSpillWriterForTesting ?? { data, dest in
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try PrivateFileWriter.writeAtomic(data, to: dest)
        }
        let lockTimeout = Self.failedSaveLockTimeoutForTesting ?? 5.0
        let useRealLock = (customIndexReader == nil && customIndexWriter == nil)
        let effectiveRemover = customRemover ?? { try FileManager.default.removeItem(at: $0) }
        Self.failedSaveSpillIOQueue.async { [weak self] in
            var indexSaved = false
            var retirementErrorsByURL: [(url: URL, error: Error)] = []
            var confirmedUnlinkedTargets: [URL] = []
            var committedEntries: [PersistedFailedSaveRecord] = []
            var committedPendingIDs: [UUID] = []
            var committedPendingByID: [UUID: (url: URL, generation: UInt64)] = [:]
            var unverifiedPendingIDs: [UUID] = []
            do {
                try Self.withFailedSaveSpillLock(in: spillDir, enabled: useRealLock, timeout: lockTimeout) {
                    let pendingSnapshot: [UUID: PendingUnindexedEntry]
                    let consentOverlays: [UUID: (includeFailureDiagnostics: Bool, metadataRevision: UInt64)]
                    if let self {
                        self.spillCoordinatorLock.lock()
                        pendingSnapshot = self.pendingUnindexedRecordsByID
                        consentOverlays = self.latestConsentOverlayByID
                        self.spillCoordinatorLock.unlock()
                    } else {
                        pendingSnapshot = [:]
                        consentOverlays = [:]
                    }

                    // H28-03: Under the lock, verify EVERY pending unindexed payload file matches its
                    // expected generation, byte length, and SHA-256 digest before indexing or clearing RAM.
                    // Recreate missing/damaged bytes from the retained snapshot when possible; otherwise
                    // refuse to promote that pending record and keep recovery explicitly pending!
                    var verifiedPendingRecords: [PersistedFailedSaveRecord] = []
                    var verifiedStrippedPendingRecords: [PersistedFailedSaveRecord] = []
                    var verifiedPendingByID: [UUID: PendingUnindexedEntry] = [:]
                    var unverifiedIDs = Set<UUID>()

                    func ensurePendingPayloadVerified(
                        _ rec: PersistedFailedSaveRecord,
                        fileURL: URL,
                        retainedSnapshot: String?
                    ) -> Bool {
                        if Self.verifySpillPayloadOnWorker(
                            at: fileURL,
                            expectedByteSize: rec.snapshotByteSize,
                            expectedDigest: rec.snapshotDigestSHA256,
                            reader: customReader
                        ) {
                            return true
                        }
                        if let snap = retainedSnapshot, !snap.isEmpty {
                            let snapData = Data(snap.utf8)
                            if snapData.count == rec.snapshotByteSize
                                && FeedbackAttachmentClient.digest(snapData) == rec.snapshotDigestSHA256 {
                                do {
                                    // H33-06: Persist and verify intent marker BEFORE writing payload.
                                    try Self.writePendingMarkerLocked(rec, in: spillDir, markerWriter: customMarkerWriter)
                                    do {
                                        try spillWriter(snapData, fileURL)
                                    } catch {
                                        try? FileManager.default.removeItem(
                                            at: Self.pendingMarkerURL(for: rec.id, generation: rec.effectiveStorageGeneration, in: spillDir)
                                        )
                                        throw error
                                    }
                                    return Self.verifySpillPayloadOnWorker(
                                        at: fileURL,
                                        expectedByteSize: rec.snapshotByteSize,
                                        expectedDigest: rec.snapshotDigestSHA256,
                                        reader: customReader
                                    )
                                } catch {
                                    return false
                                }
                            }
                        }
                        return false
                    }

                    for (pendingID, pendingVal) in pendingSnapshot where !removedIDs.contains(pendingID) {
                        let candidateSnap = !pendingVal.snapshot.isEmpty ? pendingVal.snapshot : pendingSnapshotsFromMain[pendingID]
                        if ensurePendingPayloadVerified(pendingVal.record, fileURL: pendingVal.fileURL, retainedSnapshot: candidateSnap) {
                            verifiedPendingRecords.append(pendingVal.record)
                            verifiedStrippedPendingRecords.append(pendingVal.strippedRecord)
                            verifiedPendingByID[pendingID] = pendingVal
                        } else {
                            unverifiedIDs.insert(pendingID)
                        }
                    }

                    var filteredLocalRecords: [PersistedFailedSaveRecord] = []
                    var filteredStrippedLocalRecords: [PersistedFailedSaveRecord] = []
                    for (rec, strippedRec) in zip(index.entries, strippedFallback.entries) {
                        if pendingIDsFromLocal.contains(rec.id) && verifiedPendingByID[rec.id] == nil {
                            let fileURL = spillDir.appendingPathComponent(rec.spilledFilename)
                            let candidateSnap = pendingSnapshotsFromMain[rec.id] ?? pendingSnapshot[rec.id]?.snapshot
                            if ensurePendingPayloadVerified(rec, fileURL: fileURL, retainedSnapshot: candidateSnap) {
                                filteredLocalRecords.append(rec)
                                filteredStrippedLocalRecords.append(strippedRec)
                            } else {
                                unverifiedIDs.insert(rec.id)
                            }
                        } else if !unverifiedIDs.contains(rec.id) {
                            filteredLocalRecords.append(rec)
                            filteredStrippedLocalRecords.append(strippedRec)
                        }
                    }
                    unverifiedPendingIDs = Array(unverifiedIDs)

                    // R42 Host F-03: Carry superseded generations/URLs attached to promoted pending
                    // replacements into durable retirement tombstones and post-commit unlinks so
                    // dismissing the row after a delayed metadata-only commit never resurrects gen N!
                    var effectiveRetiredByFilename: [String: RetiredFailedSaveRecord] = Dictionary(
                        retiredRecordsToPersist.map { ($0.spilledFilename, $0) },
                        uniquingKeysWith: { a, b in b.storageGeneration > a.storageGeneration ? b : a }
                    )
                    var effectiveRetiringTargetsByFilename: [String: (url: URL, record: RetiredFailedSaveRecord)] = Dictionary(
                        resolvedRetiringTargets.map { ($0.record.spilledFilename, $0) },
                        uniquingKeysWith: { a, b in b.record.storageGeneration > a.record.storageGeneration ? b : a }
                    )
                    for (_, pendingVal) in verifiedPendingByID {
                        for superseded in pendingVal.supersededTargets {
                            let name = superseded.record.spilledFilename
                            guard name != pendingVal.record.spilledFilename else { continue }
                            if let prev = effectiveRetiredByFilename[name] {
                                if superseded.record.storageGeneration > prev.storageGeneration {
                                    effectiveRetiredByFilename[name] = superseded.record
                                }
                            } else {
                                effectiveRetiredByFilename[name] = superseded.record
                            }
                            if let prevTarget = effectiveRetiringTargetsByFilename[name] {
                                if superseded.record.storageGeneration > prevTarget.record.storageGeneration {
                                    effectiveRetiringTargetsByFilename[name] = superseded
                                }
                            } else {
                                effectiveRetiringTargetsByFilename[name] = superseded
                            }
                        }
                    }
                    let effectiveRetiredRecords = Array(effectiveRetiredByFilename.values).sorted { $0.spilledFilename < $1.spilledFilename }
                    let effectiveRetiringTargets = Array(effectiveRetiringTargetsByFilename.values).sorted { $0.record.spilledFilename < $1.record.spilledFilename }

                    committedEntries = try Self.mergeAndPublishIndexLocked(
                        localRecords: filteredLocalRecords,
                        strippedLocalRecords: filteredStrippedLocalRecords,
                        pendingUnindexedRecords: verifiedPendingRecords,
                        strippedPendingUnindexedRecords: verifiedStrippedPendingRecords,
                        latestConsentOverlays: consentOverlays,
                        retainedUnreadableRecords: retainedUnreadable,
                        explicitlyRemovedIDs: removedIDs,
                        additionalRetiredRecords: effectiveRetiredRecords,
                        spillDir: spillDir,
                        indexURL: indexURL,
                        maxIndexBytes: maxIndexBytes,
                        customIndexReader: customIndexReader,
                        customIndexWriter: customIndexWriter
                    )
                    indexSaved = true
                    for removedID in removedIDs {
                        Self.removePendingMarkersLocked(for: removedID, upToGeneration: nil, in: spillDir)
                    }
                    let committedByID = Dictionary(committedEntries.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                    // H29-05: Perform ALL payload verification reads and marker filesystem operations
                    // OUTSIDE `spillCoordinatorLock` so a slow spill read never blocks `@MainActor`
                    // toggles or dismissals; reacquire briefly ONLY to retire matching generations!
                    var verifiedToRetireFromPending: [UUID: (url: URL, generation: UInt64, pendingGen: UInt64)] = [:]
                    for (pendingID, pendingVal) in pendingSnapshot where !removedIDs.contains(pendingID) {
                        if verifiedPendingByID[pendingID] != nil,
                           let committed = committedByID[pendingID],
                           committed.effectiveStorageGeneration >= pendingVal.record.effectiveStorageGeneration,
                           Self.verifySpillPayloadOnWorker(
                            at: spillDir.appendingPathComponent(committed.spilledFilename),
                            expectedByteSize: committed.snapshotByteSize,
                            expectedDigest: committed.snapshotDigestSHA256,
                            reader: customReader
                           ) {
                            Self.removePendingMarkersLocked(for: pendingID, upToGeneration: committed.effectiveStorageGeneration, in: spillDir)
                            verifiedToRetireFromPending[pendingID] = (
                                url: spillDir.appendingPathComponent(committed.spilledFilename),
                                generation: committed.effectiveStorageGeneration,
                                pendingGen: pendingVal.record.effectiveStorageGeneration
                            )
                        }
                    }
                    if let self {
                        self.spillCoordinatorLock.lock()
                        for pendingID in pendingSnapshot.keys where removedIDs.contains(pendingID) {
                            self.pendingUnindexedRecordsByID.removeValue(forKey: pendingID)
                        }
                        for (pendingID, info) in verifiedToRetireFromPending {
                            if let currentPending = self.pendingUnindexedRecordsByID[pendingID],
                               currentPending.record.effectiveStorageGeneration <= info.generation {
                                self.pendingUnindexedRecordsByID.removeValue(forKey: pendingID)
                            }
                            committedPendingIDs.append(pendingID)
                            committedPendingByID[pendingID] = (url: info.url, generation: info.generation)
                        }
                        self.spillCoordinatorLock.unlock()
                    }
                    for localPendingID in pendingIDsFromLocal where !removedIDs.contains(localPendingID) && committedPendingByID[localPendingID] == nil && !unverifiedIDs.contains(localPendingID) {
                        if let committed = committedByID[localPendingID],
                           Self.verifySpillPayloadOnWorker(
                            at: spillDir.appendingPathComponent(committed.spilledFilename),
                            expectedByteSize: committed.snapshotByteSize,
                            expectedDigest: committed.snapshotDigestSHA256,
                            reader: customReader
                           ) {
                            Self.removePendingMarkersLocked(for: localPendingID, upToGeneration: committed.effectiveStorageGeneration, in: spillDir)
                            committedPendingIDs.append(localPendingID)
                            committedPendingByID[localPendingID] = (
                                url: spillDir.appendingPathComponent(committed.spilledFilename),
                                generation: committed.effectiveStorageGeneration
                            )
                        }
                    }
                    var prunedRetiredAfterUnlink = Set<String>()
                    // R40 F-06 & R42 Host F-03: Retire EVERY targeted payload (indexed, pending
                    // replacement, AND superseded older generations) independently, pruning a
                    // tombstone ONLY when its own deletion succeeds or returns ENOENT!
                    for target in effectiveRetiringTargets {
                        let retiredURL = target.url
                        do {
                            try effectiveRemover(retiredURL)
                            prunedRetiredAfterUnlink.insert(retiredURL.lastPathComponent)
                            confirmedUnlinkedTargets.append(retiredURL)
                        } catch {
                            if Self.isNoSuchFileError(error) {
                                prunedRetiredAfterUnlink.insert(retiredURL.lastPathComponent)
                                confirmedUnlinkedTargets.append(retiredURL)
                            } else {
                                retirementErrorsByURL.append((retiredURL, error))
                            }
                        }
                    }
                    // H-17 & R40 F-06: Once unlink is verified (or ENOENT), prune ONLY the
                    // confirmed tombstones from the index while still holding the lock; any failed
                    // unlink keeps its tombstone durably recorded in `failed-saves-index.json`!
                    if !prunedRetiredAfterUnlink.isEmpty {
                        _ = try? Self.mergeAndPublishIndexLocked(
                            localRecords: filteredLocalRecords,
                            strippedLocalRecords: filteredStrippedLocalRecords,
                            pendingUnindexedRecords: verifiedPendingRecords,
                            strippedPendingUnindexedRecords: verifiedStrippedPendingRecords,
                            latestConsentOverlays: consentOverlays,
                            retainedUnreadableRecords: retainedUnreadable,
                            explicitlyRemovedIDs: removedIDs,
                            additionalRetiredRecords: effectiveRetiredRecords,
                            prunedRetiredFilenames: prunedRetiredAfterUnlink,
                            spillDir: spillDir,
                            indexURL: indexURL,
                            maxIndexBytes: maxIndexBytes,
                            customIndexReader: customIndexReader,
                            customIndexWriter: customIndexWriter
                        )
                    }
                }
            } catch {
                indexSaved = false
            }
            let effectiveSucceededIDs = indexSaved ? Array(Set(succeededEntryIDs + committedPendingIDs)) : []
            let effectiveFailedIDs = Array(Set(failedEntryIDs + unverifiedPendingIDs))
            let effectiveIndexSaved = indexSaved && unverifiedPendingIDs.isEmpty
            let fullyDurable = priorSpillSucceeded && effectiveIndexSaved
            Task { @MainActor [weak self] in
                if let self {
                    if indexSaved {
                        self.pendingExplicitlyRemovedFailedSaveIDs.subtract(removedIDs)
                        let unlinkedNames = Set(confirmedUnlinkedTargets.map(\.lastPathComponent))
                        if !unlinkedNames.isEmpty {
                            self.pendingRetiredFailedSaveRecords.removeAll { unlinkedNames.contains($0.spilledFilename) }
                        }
                        for (committedID, info) in committedPendingByID {
                            self.mutateFailedReportSave(committedID) { item in
                                if item.pendingUnindexedSpillURL != nil && !item.isSpillWriteInFlight {
                                    item.spilledSnapshotURL = info.url
                                    item.committedSpillGeneration = max(item.committedSpillGeneration, info.generation)
                                    item.pendingUnindexedSpillURL = nil
                                    item.pendingUnindexedSpillGeneration = nil
                                }
                            }
                        }
                        self.trimFailedSaveInMemoryCacheToBudget()
                        for unlinkedURL in confirmedUnlinkedTargets {
                            self.failedSpillCleanupFailures.removeAll { $0.url.standardizedFileURL == unlinkedURL.standardizedFileURL }
                        }
                        for (failedURL, failedErr) in retirementErrorsByURL {
                            self.recordFailedSpillCleanupFailure(url: failedURL, error: failedErr)
                        }
                        if unverifiedPendingIDs.isEmpty {
                            if self.statusKey == "Could not save recovery metadata for failed reports. Keep this window open and save a copy." {
                                self.setManagedStatusKey(nil)
                            }
                        } else {
                            self.setManagedStatusKey("Could not save recovery metadata for failed reports. Keep this window open and save a copy.")
                        }
                    } else {
                        self.setManagedStatusKey("Could not save recovery metadata for failed reports. Keep this window open and save a copy.")
                    }
                    self.endRecoveryPersistenceToken(
                        effectiveToken,
                        durable: fullyDurable,
                        indexGeneration: indexGeneration,
                        indexSaved: effectiveIndexSaved,
                        succeededEntryIDs: effectiveSucceededIDs,
                        failedEntryIDs: effectiveFailedIDs
                    )
                }
                completion?()
            }
        }
    }

    /// Coordinated startup recovery: reconciles interrupted material discard transactions FIRST
    /// so restored drafts are visible to the subsequent failed-save and material scans, and
    /// propagates incomplete discard reconciliation into visible recovery UI (H33-15).
    func reconcileStartupRecoveryOnLaunch(completion: (() -> Void)? = nil) {
        FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsWithResultAsync { [weak self] hadIncomplete in
            Task { @MainActor [weak self] in
                guard let self else {
                    completion?()
                    return
                }
                self.reconcilePersistedFailedSavesOnLaunch(
                    priorDiscardReconciliationFailed: hadIncomplete,
                    completion: completion
                )
            }
        }
    }

    /// Reconciles persisted failed-save spill files against their on-disk index on launch under
    /// the shared cross-process lock: restores valid indexed snapshots WITHOUT recording fresh
    /// error events in history (`H25-15`), preserves transiently unreadable records across later
    /// mutations (`H26-06`), skips active in-flight spills from concurrent writers (`H26-07`),
    /// skips orphan deletion whenever the recovery index is unreadable/oversized/corrupt or any
    /// payload fails transiently (`H25-01`), preserves well-formed unowned payloads (`H33-06`),
    /// bounds startup index writes (`H33-18`), and surfaces confirmed deletion failures (`H24-18`).
    func reconcilePersistedFailedSavesOnLaunch(
        priorDiscardReconciliationFailed: Bool = false,
        completion: (() -> Void)? = nil
    ) {
        let spillDir = Self.failedSaveSpillDirectory
        let indexURL = spillDir.appendingPathComponent(Self.failedSaveIndexFilename)
        let scanStartEpoch = failedSaveMutationEpoch
        var capturedRowRevisions: [UUID: UInt64] = [:]
        var activeSpillNames = Set(allFailedReportSaves.compactMap { $0.spilledSnapshotURL?.lastPathComponent })
        for entry in allFailedReportSaves {
            capturedRowRevisions[entry.id] = entry.rowSyncRevision
            if let pendingName = entry.pendingUnindexedSpillURL?.lastPathComponent {
                activeSpillNames.insert(pendingName)
            }
        }
        let maxIndexBytes = Self.maxFailedSaveIndexBytes
        let indexReader = Self.failedSaveIndexReaderForTesting
        let reader = Self.failedSaveSpillReaderForTesting
        let remover = Self.failedSaveSpillRemoverForTesting ?? { try FileManager.default.removeItem(at: $0) }
        let enumerator = Self.failedSaveSpillDirectoryEnumeratorForTesting
        let lockTimeout = Self.failedSaveLockTimeoutForTesting ?? 5.0
        let useRealLock = (indexReader == nil && enumerator == nil)
        Self.failedSaveSpillIOQueue.async { [weak self] in
            enum IndexReadClassification {
                case absent
                case loaded(PersistedFailedSaveIndex)
                case corrupt(Error)
                case unreadable(Error)
            }

            var validRecords: [(record: PersistedFailedSaveRecord, fileURL: URL)] = []
            var transientUnreadableRecords: [PersistedFailedSaveRecord] = []
            var retainedRecordsForIndex: [PersistedFailedSaveRecord] = []
            var survivingRetiredRecords: [RetiredFailedSaveRecord] = []
            var retiredGenByID: [UUID: UInt64] = [:]
            var retiredFilenames = Set<String>()
            var declaredGenByID: [UUID: UInt64] = [:]
            var corruptedDetected = false
            var cleanupErrors: [(URL, Error, FileIdentity?)] = []
            var inventoryIncomplete = false
            var inventoryFailureKind: FailedSaveInventoryFailureKind? = nil
            var inventoryFailureError: Error? = nil

            func recordInventoryFailure(_ kind: FailedSaveInventoryFailureKind, error: Error?) {
                inventoryIncomplete = true
                if inventoryFailureKind == nil {
                    inventoryFailureKind = kind
                    inventoryFailureError = error
                }
            }

            let runLockedWork: () -> Void = {
                let inFlightNames = Self.inFlightSpillFilenames(in: spillDir)
                var keptFilenames = activeSpillNames.union(inFlightNames)
                if let self {
                    self.spillCoordinatorLock.lock()
                    for pending in self.pendingUnindexedRecordsByID.values {
                        keptFilenames.insert(pending.fileURL.lastPathComponent)
                    }
                    self.spillCoordinatorLock.unlock()
                }
                var indexChanged = false

                let indexState: IndexReadClassification = {
                    do {
                        let rawIndex: Data
                        if let indexReader {
                            rawIndex = try indexReader(indexURL)
                            if rawIndex.count > maxIndexBytes {
                                return .corrupt(CocoaError(.fileReadCorruptFile))
                            }
                        } else {
                            rawIndex = try BoundedFileReader.read(indexURL, maxBytes: maxIndexBytes, rejectSymlink: true)
                        }
                        // H-18: Enforce supported schema version before trusting or rewriting the index.
                        do {
                            let decoded = try Self.decodeValidatedFailedSaveIndex(rawIndex)
                            return .loaded(decoded)
                        } catch {
                            return .corrupt(error)
                        }
                    } catch {
                        if Self.isNoSuchFileError(error) {
                            return .absent
                        }
                        if (error as? CocoaError)?.code == .fileReadTooLarge {
                            return .corrupt(error)
                        }
                        return .unreadable(error)
                    }
                }()

                var damagedIndexRecords: [PersistedFailedSaveRecord] = []
                var missingTargetRecords: [PersistedFailedSaveRecord] = []
                var corruptedIndexRecords: [(record: PersistedFailedSaveRecord, fileURL: URL)] = []
                var protectedIDsFromSweep: Set<UUID> = []
                var indexReadBlockedDirectoryScan = false
                switch indexState {
                case .corrupt(let err):
                    // H25-01 / H26-06 / H-18 / H-05: Preserve every file untouched and record corrupt-index failure.
                    indexReadBlockedDirectoryScan = true
                    recordInventoryFailure(.corruptIndex, error: err)
                case .unreadable(let err):
                    // H25-01 / H26-06 / H-05: Preserve every file untouched and record transient read failure.
                    indexReadBlockedDirectoryScan = true
                    recordInventoryFailure(.readFailure, error: err)
                case .absent:
                    break
                case .loaded(let decoded):
                    // R41 F-02: Validate record ID, generation, and filename TOGETHER on BOTH retired
                    // and active entries before populating `retiredGenByID` or `declaredGenByID` so a
                    // damaged index entry can never suppress orphan recovery or delete a valid payload!
                    for retired in decoded.retiredEntries ?? [] {
                        guard Self.isValidRecordFilenameAndGeneration(
                            id: retired.id,
                            filename: retired.spilledFilename,
                            storageGeneration: retired.storageGeneration
                        ) else {
                            recordInventoryFailure(.corruptIndex, error: CocoaError(.fileReadCorruptFile))
                            protectedIDsFromSweep.insert(retired.id)
                            keptFilenames.insert(retired.spilledFilename)
                            survivingRetiredRecords.append(retired)
                            continue
                        }
                        retiredGenByID[retired.id] = max(retiredGenByID[retired.id] ?? 0, retired.storageGeneration)
                        retiredFilenames.insert(retired.spilledFilename)
                        keptFilenames.insert(retired.spilledFilename)
                        let retiredURL = spillDir.appendingPathComponent(retired.spilledFilename)
                        let retiredPreID = PrivateFileWriter.lstatRevision(at: retiredURL)?.identity
                        do {
                            try remover(retiredURL)
                            indexChanged = true
                        } catch {
                            if Self.isNoSuchFileError(error) {
                                indexChanged = true
                            } else {
                                survivingRetiredRecords.append(retired)
                                cleanupErrors.append((retiredURL, error, retiredPreID))
                            }
                        }
                    }
                    for rec in decoded.entries {
                        guard Self.isValidRecordFilenameAndGeneration(
                            id: rec.id,
                            filename: rec.spilledFilename,
                            storageGeneration: rec.storageGeneration
                        ) else {
                            // R41 F-02: Mismatched ID/generation/filename -> keep questionable files,
                            // flag incomplete inventory, and inspect disk candidates against stored digest!
                            recordInventoryFailure(.corruptIndex, error: CocoaError(.fileReadCorruptFile))
                            damagedIndexRecords.append(rec)
                            protectedIDsFromSweep.insert(rec.id)
                            keptFilenames.insert(rec.spilledFilename)
                            continue
                        }
                        let fileURL = spillDir.appendingPathComponent(rec.spilledFilename)
                        enum PayloadStatus {
                            case valid
                            case missing
                            case corrupted
                            case transientIOError(Error)
                        }
                        let payloadStatus: PayloadStatus = {
                            // R40 F-02: Validate `snapshotByteSize` before computing read bounds so
                            // corrupt negative or `Int.max` lengths never trap in `BoundedFileReader`.
                            guard let maxAllowedBytes = Self.validatedFailedSaveReadLimit(for: rec.snapshotByteSize) else {
                                return .corrupted
                            }
                            do {
                                let data: Data
                                if let reader {
                                    data = try reader(fileURL)
                                } else {
                                    data = try BoundedFileReader.read(fileURL, maxBytes: maxAllowedBytes, rejectSymlink: true)
                                }
                                if data.count == rec.snapshotByteSize
                                    && FeedbackAttachmentClient.digest(data) == rec.snapshotDigestSHA256
                                    && String(data: data, encoding: .utf8) != nil {
                                    return .valid
                                }
                                return .corrupted
                            } catch {
                                if Self.isNoSuchFileError(error) {
                                    return .missing
                                }
                                return .transientIOError(error)
                            }
                        }()
                        switch payloadStatus {
                        case .valid:
                            declaredGenByID[rec.id] = max(declaredGenByID[rec.id] ?? 0, rec.effectiveStorageGeneration)
                            // H-19: When a previously quarantined record passes fresh byte-size,
                            // digest, and UTF-8 validation (byte-exact repair), clear its quarantine
                            // flag and matching warning key and republish the repaired index record.
                            let repaired: PersistedFailedSaveRecord
                            if rec.snapshotCorrupted || rec.lastRetryErrorKey == Self.corruptedSnapshotWarningKey {
                                repaired = rec.clearingCorrupted(warningKey: Self.corruptedSnapshotWarningKey)
                                indexChanged = true
                            } else {
                                repaired = rec
                            }
                            validRecords.append((repaired, fileURL))
                            retainedRecordsForIndex.append(repaired)
                            keptFilenames.insert(repaired.spilledFilename)
                        case .transientIOError(let ioErr):
                            declaredGenByID[rec.id] = max(declaredGenByID[rec.id] ?? 0, rec.effectiveStorageGeneration)
                            // H25-01 & H26-06: Preserve temporarily unreadable payloads AND retain
                            // their index records across subsequent store mutations!
                            recordInventoryFailure(.readFailure, error: ioErr)
                            transientUnreadableRecords.append(rec)
                            retainedRecordsForIndex.append(rec)
                            keptFilenames.insert(rec.spilledFilename)
                        case .corrupted:
                            declaredGenByID[rec.id] = max(declaredGenByID[rec.id] ?? 0, rec.effectiveStorageGeneration)
                            // H-02: Quarantine byte-count/digest mismatches with their ORIGINAL
                            // metadata intact (never dropping from `keptFilenames` or re-hashing in
                            // the orphan scan!), surface an integrity warning, and allow salvage
                            // only as an explicitly incomplete copy.
                            protectedIDsFromSweep.insert(rec.id)
                            corruptedDetected = true
                            let quarantined = rec.markingCorrupted(warningKey: Self.corruptedSnapshotWarningKey)
                            if !rec.snapshotCorrupted || rec.lastRetryErrorKey != Self.corruptedSnapshotWarningKey {
                                indexChanged = true
                            }
                            corruptedIndexRecords.append((quarantined, fileURL))
                            validRecords.append((quarantined, fileURL))
                            retainedRecordsForIndex.append(quarantined)
                            keptFilenames.insert(rec.spilledFilename)
                        case .missing:
                            // R41 F-02: Do NOT suppress older surviving generations or delete files
                            // for an active record whose target file is missing until directory scan
                            // checks for surviving copies!
                            missingTargetRecords.append(rec)
                            protectedIDsFromSweep.insert(rec.id)
                            indexChanged = true
                        }
                    }
                }

                if !indexReadBlockedDirectoryScan {
                    let listedURLs: [URL]
                    var enumerationFailed = false
                    do {
                        if let enumerator {
                            listedURLs = try enumerator(spillDir)
                        } else {
                            listedURLs = try FileManager.default.contentsOfDirectory(at: spillDir, includingPropertiesForKeys: nil)
                        }
                    } catch {
                        if Self.isNoSuchFileError(error) {
                            listedURLs = []
                        } else {
                            listedURLs = []
                            enumerationFailed = true
                            recordInventoryFailure(.readFailure, error: error)
                        }
                    }
                    if !enumerationFailed {
                        // R41 F-02: Reconcile damaged (mismatched ID/generation/filename) and
                        // missing-target active records against candidate files on disk BEFORE any
                        // cleanup sweep: keep EVERY questionable file, check candidate bytes against
                        // stored size + SHA-256 before repairing, and preserve surviving older copies!
                        var repairedDamagedIndexRecord = false
                        if !damagedIndexRecords.isEmpty || !missingTargetRecords.isEmpty || !corruptedIndexRecords.isEmpty {
                            let candidatesByID: [UUID: [(url: URL, name: String, generation: UInt64)]] = {
                                var grouped: [UUID: [(url: URL, name: String, generation: UInt64)]] = [:]
                                for fileURL in listedURLs {
                                    let name = fileURL.lastPathComponent
                                    guard !retiredFilenames.contains(name),
                                          let parsed = Self.parseStructuredFailedSaveFilename(name),
                                          retiredGenByID[parsed.id].map({ $0 >= parsed.generation }) != true else {
                                        continue
                                    }
                                    grouped[parsed.id, default: []].append((fileURL, name, parsed.generation))
                                }
                                for key in grouped.keys {
                                    grouped[key]?.sort { $0.generation > $1.generation }
                                }
                                return grouped
                            }()

                            for rec in damagedIndexRecords {
                                let candidates = candidatesByID[rec.id] ?? []
                                for c in candidates { keptFilenames.insert(c.name) }
                                var matchedCandidate: (url: URL, name: String, generation: UInt64)? = nil
                                if let maxAllowedBytes = Self.validatedFailedSaveReadLimit(for: rec.snapshotByteSize) {
                                    for c in candidates {
                                        do {
                                            let data: Data
                                            if let reader {
                                                data = try reader(c.url)
                                            } else {
                                                data = try BoundedFileReader.read(c.url, maxBytes: maxAllowedBytes, rejectSymlink: true)
                                            }
                                            if data.count == rec.snapshotByteSize
                                                && FeedbackAttachmentClient.digest(data) == rec.snapshotDigestSHA256
                                                && String(data: data, encoding: .utf8) != nil {
                                                matchedCandidate = c
                                                break
                                            }
                                        } catch {
                                            if !Self.isNoSuchFileError(error) {
                                                recordInventoryFailure(.readFailure, error: error)
                                            }
                                        }
                                    }
                                }
                                if let matched = matchedCandidate {
                                    let repaired = rec.withRepairedStorage(filename: matched.name, generation: matched.generation)
                                    declaredGenByID[rec.id] = max(declaredGenByID[rec.id] ?? 0, matched.generation)
                                    validRecords.append((repaired, matched.url))
                                    retainedRecordsForIndex.append(repaired)
                                    keptFilenames.insert(matched.name)
                                    repairedDamagedIndexRecord = true
                                } else {
                                    retainedRecordsForIndex.append(rec)
                                }
                            }

                            for rec in missingTargetRecords {
                                let candidates = candidatesByID[rec.id] ?? []
                                recordInventoryFailure(.corruptIndex, error: CocoaError(.fileReadCorruptFile))
                                if candidates.isEmpty {
                                    // R49 Host F-02: Never silently prune a missing-target active
                                    // record when no surviving sibling exists; keep it in the
                                    // index and surface incomplete inventory until explicitly resolved.
                                    corruptedDetected = true
                                    retainedRecordsForIndex.append(rec)
                                    continue
                                }
                                for c in candidates { keptFilenames.insert(c.name) }
                                var recovered = false
                                if let maxAllowedBytes = Self.validatedFailedSaveReadLimit(for: rec.snapshotByteSize) {
                                    for c in candidates {
                                        do {
                                            let data: Data
                                            if let reader {
                                                data = try reader(c.url)
                                            } else {
                                                data = try BoundedFileReader.read(c.url, maxBytes: maxAllowedBytes, rejectSymlink: true)
                                            }
                                            if data.count == rec.snapshotByteSize
                                                && FeedbackAttachmentClient.digest(data) == rec.snapshotDigestSHA256
                                                && String(data: data, encoding: .utf8) != nil {
                                                let repaired = rec.withRepairedStorage(filename: c.name, generation: c.generation)
                                                validRecords.append((repaired, c.url))
                                                retainedRecordsForIndex.append(repaired)
                                                repairedDamagedIndexRecord = true
                                                recovered = true
                                                break
                                            }
                                        } catch {
                                            if !Self.isNoSuchFileError(error) {
                                                recordInventoryFailure(.readFailure, error: error)
                                            }
                                        }
                                    }
                                }
                                if !recovered {
                                    // R42 Host F-02: Never bless a byte-mismatched or different-origin
                                    // sibling generation as an exact clean saved report! Require the
                                    // expected origin UUID, keep original verification evidence, and
                                    // quarantine as `snapshotCorrupted: true` for explicit salvage only.
                                    for c in candidates {
                                        do {
                                            let data: Data
                                            if let reader {
                                                data = try reader(c.url)
                                            } else {
                                                data = try BoundedFileReader.read(c.url, maxBytes: 32 * 1024 * 1024, rejectSymlink: true)
                                            }
                                            if let text = String(data: data, encoding: .utf8),
                                               let originID = Self.parseWellFormedReportOriginIncidentID(from: text),
                                               originID == rec.originIncidentID {
                                                corruptedDetected = true
                                                let quarantinedRec = PersistedFailedSaveRecord(
                                                    id: rec.id,
                                                    originIncidentID: rec.originIncidentID,
                                                    originNotesRevision: rec.originNotesRevision,
                                                    originDiagnosticsRevision: rec.originDiagnosticsRevision,
                                                    originDiagnosticsContentRevision: rec.originDiagnosticsContentRevision,
                                                    originSaveRequestID: rec.originSaveRequestID,
                                                    snapshotDigestSHA256: rec.snapshotDigestSHA256,
                                                    snapshotByteSize: rec.snapshotByteSize,
                                                    spilledFilename: c.name,
                                                    storageGeneration: c.generation,
                                                    metadataRevision: rec.metadataRevision,
                                                    defaultFilename: rec.defaultFilename,
                                                    isArchivedOldestDraft: rec.isArchivedOldestDraft,
                                                    needsMaterialReassembly: rec.needsMaterialReassembly,
                                                    expectedMaterialEditRevision: rec.expectedMaterialEditRevision,
                                                    expectedPersistentMaterialVersionDigest: rec.expectedPersistentMaterialVersionDigest,
                                                    unverifiableMaterialBaseline: rec.unverifiableMaterialBaseline,
                                                    parentNotesAtFailure: rec.parentNotesAtFailure,
                                                    parentIncludeDiagnosticsAtFailure: rec.parentIncludeDiagnosticsAtFailure,
                                                    materialsDriftDetected: rec.materialsDriftDetected,
                                                    materialReadFailed: rec.materialReadFailed,
                                                    snapshotCorrupted: true,
                                                    lastRetryErrorKey: rec.lastRetryErrorKey,
                                                    includeFailureDiagnostics: rec.includeFailureDiagnostics,
                                                    isOverflow: rec.isOverflow,
                                                    persistedIncident: rec.persistedIncident
                                                )
                                                validRecords.append((quarantinedRec, c.url))
                                                retainedRecordsForIndex.append(quarantinedRec)
                                                recovered = true
                                                break
                                            }
                                        } catch {
                                            if !Self.isNoSuchFileError(error) {
                                                recordInventoryFailure(.readFailure, error: error)
                                            }
                                        }
                                    }
                                }
                                if !recovered {
                                    corruptedDetected = true
                                    retainedRecordsForIndex.append(rec)
                                }
                            }
                            // R59 H-F01: Search non-retired siblings of any `.corrupted` indexed
                            // record for an exact byte-size + SHA-256 + UTF-8 match and promote
                            // the intact copy before any sweep can remove it!
                            var repairedCorruptedCount = 0
                            for (quarantinedRec, _) in corruptedIndexRecords {
                                let candidates = (candidatesByID[quarantinedRec.id] ?? []).filter { $0.name != quarantinedRec.spilledFilename }
                                for c in candidates { keptFilenames.insert(c.name) }
                                var matchedIntact: (url: URL, name: String, generation: UInt64)? = nil
                                if let maxAllowedBytes = Self.validatedFailedSaveReadLimit(for: quarantinedRec.snapshotByteSize) {
                                    for c in candidates {
                                        do {
                                            let data: Data
                                            if let reader {
                                                data = try reader(c.url)
                                            } else {
                                                data = try BoundedFileReader.read(c.url, maxBytes: maxAllowedBytes, rejectSymlink: true)
                                            }
                                            if data.count == quarantinedRec.snapshotByteSize
                                                && FeedbackAttachmentClient.digest(data) == quarantinedRec.snapshotDigestSHA256
                                                && String(data: data, encoding: .utf8) != nil {
                                                matchedIntact = c
                                                break
                                            }
                                        } catch {
                                            if !Self.isNoSuchFileError(error) {
                                                recordInventoryFailure(.readFailure, error: error)
                                            }
                                        }
                                    }
                                }
                                if let matched = matchedIntact {
                                    let repaired = quarantinedRec
                                        .withRepairedStorage(filename: matched.name, generation: matched.generation)
                                        .clearingCorrupted(warningKey: Self.corruptedSnapshotWarningKey)
                                    validRecords.removeAll { $0.record.id == quarantinedRec.id }
                                    retainedRecordsForIndex.removeAll { $0.id == quarantinedRec.id }
                                    validRecords.append((repaired, matched.url))
                                    retainedRecordsForIndex.append(repaired)
                                    keptFilenames.insert(matched.name)
                                    repairedDamagedIndexRecord = true
                                    repairedCorruptedCount += 1
                                    indexChanged = true
                                }
                            }
                            if repairedCorruptedCount > 0 {
                                corruptedDetected = validRecords.contains { $0.record.snapshotCorrupted }
                                    || missingTargetRecords.contains { m in
                                        !validRecords.contains { $0.record.id == m.id && !$0.record.snapshotCorrupted }
                                    }
                            }
                            if repairedDamagedIndexRecord,
                               !retainedRecordsForIndex.isEmpty,
                               let repairedData = Self.encodeBoundedFailedSaveIndex(
                                   retainedRecordsForIndex,
                                   retiredEntries: survivingRetiredRecords,
                                   maxIndexBytes: maxIndexBytes
                               ) {
                                if (try? PrivateFileWriter.writeAtomic(repairedData, to: indexURL)) == nil {
                                    recordInventoryFailure(.readFailure, error: CocoaError(.fileWriteUnknown))
                                }
                            }
                        }
                        if !inventoryIncomplete {
                        // H28-03, H29-01, H29-03: Inspect cross-process durable pending ownership
                        // markers under the lock BEFORE sweeping unlisted spill files.
                        // - Preserve marker & payload and skip orphan sweep on indeterminate I/O or
                        //   unreadable/corrupted markers (`H29-01`).
                        // - Promote verified dead-owner interrupted saves directly into the index
                        //   (or synthesize a local snapshot recovery row for legacy v1 markers) (`H29-03`).
                        var committedGenByID: [UUID: UInt64] = Dictionary(
                            retainedRecordsForIndex.map { ($0.id, $0.effectiveStorageGeneration) },
                            uniquingKeysWith: { max($0, $1) }
                        )
                        var promotedMarkerByID: [UUID: (markerURL: URL, record: PersistedFailedSaveRecord, fileURL: URL)] = [:]
                        var markerURLsToDeleteAfterIndexPublish: [URL] = []
                        for fileURL in listedURLs {
                            let name = fileURL.lastPathComponent
                            guard name.hasPrefix(Self.failedSavePendingMarkerPrefix), name.hasSuffix(".json") else { continue }
                            let markerData: Data
                            do {
                                markerData = try BoundedFileReader.read(fileURL, maxBytes: 256 * 1024, rejectSymlink: true)
                            } catch {
                                if !Self.isNoSuchFileError(error) {
                                    // H29-01: Unreadable pending marker leaves ownership uncertain -> skip sweep!
                                    recordInventoryFailure(.readFailure, error: error)
                                }
                                continue
                            }
                            guard let marker = try? JSONDecoder().decode(PendingSpillOwnershipMarker.self, from: markerData),
                                  marker.version == 1,
                                  Self.validatedFailedSaveReadLimit(for: marker.snapshotByteSize) != nil,
                                  !marker.spilledFilename.contains("/"),
                                  marker.spilledFilename.hasPrefix("failed-save-"),
                                  marker.spilledFilename.hasSuffix(".md") else {
                                // H29-01 & R40 F-02: Undecodable/malformed/invalid-length pending
                                // marker leaves ownership uncertain -> isolate safely and skip sweep!
                                recordInventoryFailure(.corruptIndex, error: CocoaError(.fileReadCorruptFile))
                                continue
                            }
                            if let committedGen = committedGenByID[marker.id], committedGen >= marker.storageGeneration {
                                try? FileManager.default.removeItem(at: fileURL)
                                continue
                            }
                            let ownerAlive = (marker.ownerPID > 0) && (Darwin.kill(marker.ownerPID, 0) == 0 || errno == EPERM)
                            // F-07: Apply retirement checks by ID, generation, and filename BEFORE
                            // promoting any pending write marker so a dismissed entry whose payload
                            // deletion failed can never resurrect while cleanup remains retryable!
                            let isRetiredMarker = retiredFilenames.contains(marker.spilledFilename)
                                || (retiredGenByID[marker.id].map { $0 >= marker.storageGeneration } ?? false)
                            if isRetiredMarker {
                                if !ownerAlive {
                                    try? FileManager.default.removeItem(at: fileURL)
                                }
                                continue
                            }
                            let payloadURL = spillDir.appendingPathComponent(marker.spilledFilename)
                            let payloadStatus = Self.classifySpillPayloadOnWorker(
                                at: payloadURL,
                                expectedByteSize: marker.snapshotByteSize,
                                expectedDigest: marker.snapshotDigestSHA256,
                                reader: reader
                            )
                            let buildMarkerRecord: (Bool) -> PersistedFailedSaveRecord = { isCorrupted in
                                let base: PersistedFailedSaveRecord
                                if let embedded = marker.record,
                                   embedded.id == marker.id,
                                   embedded.spilledFilename == marker.spilledFilename,
                                   embedded.snapshotByteSize == marker.snapshotByteSize,
                                   embedded.snapshotDigestSHA256 == marker.snapshotDigestSHA256 {
                                    base = embedded
                                } else {
                                    base = PersistedFailedSaveRecord(
                                        id: marker.id,
                                        originIncidentID: marker.id,
                                        originNotesRevision: 0,
                                        originDiagnosticsRevision: 0,
                                        originDiagnosticsContentRevision: 0,
                                        originSaveRequestID: 0,
                                        snapshotDigestSHA256: marker.snapshotDigestSHA256,
                                        snapshotByteSize: marker.snapshotByteSize,
                                        spilledFilename: marker.spilledFilename,
                                        storageGeneration: marker.storageGeneration,
                                        metadataRevision: 0,
                                        defaultFilename: "FluxMarkdown-report.md",
                                        isArchivedOldestDraft: false,
                                        needsMaterialReassembly: false,
                                        expectedMaterialEditRevision: nil,
                                        expectedPersistentMaterialVersionDigest: nil,
                                        unverifiableMaterialBaseline: false,
                                        parentNotesAtFailure: nil,
                                        parentIncludeDiagnosticsAtFailure: nil,
                                        materialsDriftDetected: false,
                                        lastRetryErrorKey: nil,
                                        includeFailureDiagnostics: true,
                                        isOverflow: false,
                                        persistedIncident: nil
                                    )
                                }
                                return isCorrupted ? base.markingCorrupted(warningKey: Self.corruptedSnapshotWarningKey) : base
                            }
                            switch payloadStatus {
                            case .indeterminate:
                                // H29-01: Transient read error (e.g. EIO) must preserve BOTH marker and
                                // payload and mark inventory incomplete so a later healthy scan recovers it!
                                keptFilenames.insert(marker.spilledFilename)
                                recordInventoryFailure(.readFailure, error: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
                            case .verified:
                                keptFilenames.insert(marker.spilledFilename)
                                if !ownerAlive {
                                    // H29-03: Dead owner left a verified interrupted snapshot before index
                                    // publication: promote the highest generation per ID into recovery!
                                    let promotedRecord = buildMarkerRecord(false)
                                    if let existingPromoted = promotedMarkerByID[marker.id] {
                                        if marker.storageGeneration > existingPromoted.record.effectiveStorageGeneration
                                            || (marker.storageGeneration == existingPromoted.record.effectiveStorageGeneration && existingPromoted.record.snapshotCorrupted) {
                                            markerURLsToDeleteAfterIndexPublish.append(existingPromoted.markerURL)
                                            promotedMarkerByID[marker.id] = (fileURL, promotedRecord, payloadURL)
                                        } else {
                                            markerURLsToDeleteAfterIndexPublish.append(fileURL)
                                        }
                                    } else {
                                        promotedMarkerByID[marker.id] = (fileURL, promotedRecord, payloadURL)
                                    }
                                }
                            case .corrupted:
                                // H-02: Present-but-damaged payload MUST reserve its filename BEFORE
                                // the orphan sweep, preserve the marker's expected byte size/digest
                                // and embedded record, and publish a quarantined entry BEFORE the
                                // marker is retired so truncated or header-damaged bytes are neither
                                // deleted nor promoted as complete!
                                keptFilenames.insert(marker.spilledFilename)
                                if !ownerAlive {
                                    corruptedDetected = true
                                    let quarantinedRecord = buildMarkerRecord(true)
                                    if let existingPromoted = promotedMarkerByID[marker.id] {
                                        if marker.storageGeneration > existingPromoted.record.effectiveStorageGeneration {
                                            markerURLsToDeleteAfterIndexPublish.append(existingPromoted.markerURL)
                                            promotedMarkerByID[marker.id] = (fileURL, quarantinedRecord, payloadURL)
                                        } else {
                                            markerURLsToDeleteAfterIndexPublish.append(fileURL)
                                        }
                                    } else {
                                        promotedMarkerByID[marker.id] = (fileURL, quarantinedRecord, payloadURL)
                                    }
                                }
                            case .missing:
                                if ownerAlive {
                                    keptFilenames.insert(marker.spilledFilename)
                                } else {
                                    try? FileManager.default.removeItem(at: fileURL)
                                }
                            }
                        }
                        if !promotedMarkerByID.isEmpty {
                            for (promotedID, info) in promotedMarkerByID {
                                let isRetiredPromoted = retiredFilenames.contains(info.record.spilledFilename)
                                    || (retiredGenByID[promotedID].map { $0 >= info.record.effectiveStorageGeneration } ?? false)
                                if isRetiredPromoted {
                                    markerURLsToDeleteAfterIndexPublish.append(info.markerURL)
                                    continue
                                }
                                if let existingCommitted = committedGenByID[promotedID], existingCommitted >= info.record.effectiveStorageGeneration {
                                    markerURLsToDeleteAfterIndexPublish.append(info.markerURL)
                                    continue
                                }
                                // R59 H-F01: Never let a damaged pending marker from an interrupted
                                // replacement displace an already-verified intact indexed copy!
                                if info.record.snapshotCorrupted,
                                   validRecords.contains(where: { $0.record.id == promotedID && !$0.record.snapshotCorrupted }) {
                                    protectedIDsFromSweep.insert(promotedID)
                                    keptFilenames.insert(info.record.spilledFilename)
                                    markerURLsToDeleteAfterIndexPublish.append(info.markerURL)
                                    indexChanged = true
                                    continue
                                }
                                if info.record.snapshotCorrupted {
                                    protectedIDsFromSweep.insert(promotedID)
                                }
                                committedGenByID[promotedID] = info.record.effectiveStorageGeneration
                                validRecords.removeAll { $0.record.id == promotedID }
                                retainedRecordsForIndex.removeAll { $0.id == promotedID }
                                validRecords.append((info.record, info.fileURL))
                                retainedRecordsForIndex.append(info.record)
                                keptFilenames.insert(info.record.spilledFilename)
                                markerURLsToDeleteAfterIndexPublish.append(info.markerURL)
                                indexChanged = true
                            }
                        }
                        if !inventoryIncomplete {
                            // H33-06: Before sweeping unlisted `failed-save-*.md` files, preserve
                            // and promote well-formed unowned report payloads (`failed-save-<UUID>-g<N>.md`
                            // with a newer generation than any committed entry and valid `Incident: <UUID>`
                            // UTF-8 report header) instead of deleting an interrupted save!
                            var unownedPromotedByID: [UUID: (record: PersistedFailedSaveRecord, fileURL: URL)] = [:]
                            var sweepCandidates: [URL] = []
                            for fileURL in listedURLs {
                                let name = fileURL.lastPathComponent
                                guard name.hasPrefix("failed-save-"), name.hasSuffix(".md"), !keptFilenames.contains(name), !retiredFilenames.contains(name) else {
                                    continue
                                }
                                if let parsed = Self.parseStructuredFailedSaveFilename(name),
                                   committedGenByID[parsed.id].map({ $0 >= parsed.generation }) != true,
                                   declaredGenByID[parsed.id].map({ $0 >= parsed.generation }) != true,
                                   retiredGenByID[parsed.id].map({ $0 >= parsed.generation }) != true {
                                    do {
                                        let data: Data
                                        if let reader {
                                            data = try reader(fileURL)
                                        } else {
                                            data = try BoundedFileReader.read(fileURL, maxBytes: 32 * 1024 * 1024, rejectSymlink: true)
                                        }
                                        if let text = String(data: data, encoding: .utf8),
                                           let originID = Self.parseWellFormedReportOriginIncidentID(from: text) {
                                            let digest = FeedbackAttachmentClient.digest(data)
                                            let promoted = PersistedFailedSaveRecord(
                                                id: parsed.id,
                                                originIncidentID: originID,
                                                originNotesRevision: 0,
                                                originDiagnosticsRevision: 0,
                                                originDiagnosticsContentRevision: 0,
                                                originSaveRequestID: 0,
                                                snapshotDigestSHA256: digest,
                                                snapshotByteSize: data.count,
                                                spilledFilename: name,
                                                storageGeneration: parsed.generation,
                                                metadataRevision: 0,
                                                defaultFilename: "FluxMarkdown-report.md",
                                                isArchivedOldestDraft: false,
                                                needsMaterialReassembly: false,
                                                expectedMaterialEditRevision: nil,
                                                expectedPersistentMaterialVersionDigest: nil,
                                                unverifiableMaterialBaseline: false,
                                                parentNotesAtFailure: nil,
                                                parentIncludeDiagnosticsAtFailure: nil,
                                                materialsDriftDetected: false,
                                                materialReadFailed: false,
                                                lastRetryErrorKey: nil,
                                                includeFailureDiagnostics: true,
                                                isOverflow: false,
                                                persistedIncident: nil
                                            )
                                            if let existing = unownedPromotedByID[parsed.id] {
                                                if parsed.generation > existing.record.effectiveStorageGeneration {
                                                    sweepCandidates.append(existing.fileURL)
                                                    unownedPromotedByID[parsed.id] = (promoted, fileURL)
                                                } else {
                                                    sweepCandidates.append(fileURL)
                                                }
                                            } else {
                                                unownedPromotedByID[parsed.id] = (promoted, fileURL)
                                            }
                                            continue
                                        }
                                    } catch {
                                        if !Self.isNoSuchFileError(error) {
                                            recordInventoryFailure(.readFailure, error: error)
                                            keptFilenames.insert(name)
                                        }
                                        continue
                                    }
                                }
                                sweepCandidates.append(fileURL)
                            }
                            for (promotedID, info) in unownedPromotedByID {
                                committedGenByID[promotedID] = info.record.effectiveStorageGeneration
                                validRecords.removeAll { $0.record.id == promotedID }
                                retainedRecordsForIndex.removeAll { $0.id == promotedID }
                                validRecords.append((info.record, info.fileURL))
                                retainedRecordsForIndex.append(info.record)
                                keptFilenames.insert(info.record.spilledFilename)
                                indexChanged = true
                            }
                            if !inventoryIncomplete {
                                for fileURL in sweepCandidates {
                                    let name = fileURL.lastPathComponent
                                    guard !keptFilenames.contains(name) else { continue }
                                    if let parsed = Self.parseStructuredFailedSaveFilename(name),
                                       protectedIDsFromSweep.contains(parsed.id) {
                                        continue
                                    }
                                    let preDeleteIdentity = PrivateFileWriter.lstatRevision(at: fileURL)?.identity
                                    do {
                                        try remover(fileURL)
                                    } catch {
                                        if !Self.isNoSuchFileError(error) {
                                            cleanupErrors.append((fileURL, error, preDeleteIdentity))
                                        }
                                    }
                                }
                            }
                        }
                        if indexChanged && !inventoryIncomplete {
                            // H33-18: Route startup promotion through the same bounded encoder
                            // as ordinary publication; if the compacted index still exceeds
                            // `maxIndexBytes`, keep the prior readable index & pending markers
                            // intact and surface incomplete inventory!
                            var promotedIndexWritten = false
                            if retainedRecordsForIndex.isEmpty && survivingRetiredRecords.isEmpty && activeSpillNames.isEmpty && inFlightNames.isEmpty {
                                try? FileManager.default.removeItem(at: indexURL)
                                promotedIndexWritten = true
                            } else if let data = Self.encodeBoundedFailedSaveIndex(retainedRecordsForIndex, retiredEntries: survivingRetiredRecords, maxIndexBytes: maxIndexBytes) {
                                if (try? PrivateFileWriter.writeAtomic(data, to: indexURL)) != nil {
                                    promotedIndexWritten = true
                                } else {
                                    inventoryIncomplete = true
                                }
                            } else {
                                inventoryIncomplete = true
                            }
                            if promotedIndexWritten {
                                for mURL in markerURLsToDeleteAfterIndexPublish {
                                    try? FileManager.default.removeItem(at: mURL)
                                }
                            }
                            indexChanged = false
                        }
                        }
                    }
                }

                if indexChanged && !inventoryIncomplete {
                    if retainedRecordsForIndex.isEmpty && survivingRetiredRecords.isEmpty && activeSpillNames.isEmpty && inFlightNames.isEmpty {
                        try? FileManager.default.removeItem(at: indexURL)
                    } else if let data = Self.encodeBoundedFailedSaveIndex(retainedRecordsForIndex, retiredEntries: survivingRetiredRecords, maxIndexBytes: maxIndexBytes) {
                        if (try? PrivateFileWriter.writeAtomic(data, to: indexURL)) == nil {
                            inventoryIncomplete = true
                        }
                    } else {
                        inventoryIncomplete = true
                    }
                }
            }

            if useRealLock {
                do {
                    try Self.withFailedSaveSpillLock(in: spillDir, enabled: true, timeout: lockTimeout) {
                        runLockedWork()
                    }
                } catch {
                    // Lock contention or directory error: treat inventory as incomplete and delete nothing!
                    let isTimeout = ((error as NSError).domain == NSPOSIXErrorDomain && (error as NSError).code == Int(ETIMEDOUT))
                    recordInventoryFailure(isTimeout ? .lockTimeout : .readFailure, error: error)
                }
            } else {
                runLockedWork()
            }

            Task { @MainActor [weak self] in
                guard let self else { completion?(); return }
                let wasRemovedSinceScanStart: (UUID) -> Bool = { id in
                    self.pendingExplicitlyRemovedFailedSaveIDs.contains(id)
                        || (self.removedFailedSaveEpochByID[id] ?? 0) > scanStartEpoch
                }
                self.hasIncompleteFailedSaveInventory = inventoryIncomplete
                if inventoryIncomplete {
                    let failureKind = inventoryFailureKind ?? .readFailure
                    let messageKey: String
                    let reason: IncidentReason
                    switch failureKind {
                    case .corruptIndex:
                        messageKey = "The saved reports index could not be read, so some saved reports may be missing from this list. Existing report files were kept on disk; reveal the folder to preserve them or retry."
                        reason = .invalidInput
                    case .lockTimeout:
                        messageKey = "Saved reports are currently busy in another operation, so some saved reports may be missing from this list. Wait a moment and retry."
                        reason = .operationFailed
                    case .readFailure:
                        messageKey = "Some saved reports could not be read from disk, so this list may be incomplete. Existing report files were kept on disk; retry or reveal the folder to preserve them."
                        reason = .operationFailed
                    }
                    let incident = ErrorFeedback.capture(
                        .fileRead,
                        error: inventoryFailureError,
                        reason: reason,
                        stage: "failed-save-scan",
                        useCachedPreferences: true
                    )
                    let draft = IncidentDraft(incident)
                    draft.includeDocument = false
                    draft.materialContext = nil
                    let priorInclude = self.failedSaveInventoryFailure?.includeDiagnostics ?? true
                    draft.includeDiagnostics = priorInclude
                    self.failedSaveInventoryFailure = FailedSaveInventoryFailure(
                        kind: failureKind,
                        messageKey: messageKey,
                        failureDraft: draft,
                        includeDiagnostics: priorInclude
                    )
                } else {
                    self.failedSaveInventoryFailure = nil
                }
                for retired in survivingRetiredRecords where !self.pendingRetiredFailedSaveRecords.contains(retired) {
                    self.pendingRetiredFailedSaveRecords.append(retired)
                }
                if !inventoryIncomplete {
                    self.retainedUnreadablePersistedRecords.removeAll()
                } else {
                    for rec in transientUnreadableRecords where !wasRemovedSinceScanStart(rec.id) {
                        self.retainedUnreadablePersistedRecords[rec.id] = rec
                    }
                }
                for (rec, fileURL) in validRecords {
                    self.retainedUnreadablePersistedRecords.removeValue(forKey: rec.id)
                    // H27-08: Never revive a row explicitly dismissed while this rescan was reading disk!
                    guard !wasRemovedSinceScanStart(rec.id) else { continue }
                    if let existing = self.findFailedReportSave(rec.id) {
                        // H-08 & R59 H-F11: Refresh verification/corruption status AND rebind an
                        // unmodified disk-backed row to a newly repaired digest-matching sibling
                        // (updating URL, storageGeneration, committedSpillGeneration, and corruption
                        // state together) while preserving newer live edits, replacements, or retries!
                        let capturedRev = capturedRowRevisions[rec.id]
                        let unchangedSinceScan = (capturedRev == nil || existing.rowSyncRevision == capturedRev)
                        if !self.inFlightFailedSaveRetryIDs.contains(rec.id), unchangedSinceScan {
                            if existing.storageGeneration == rec.effectiveStorageGeneration,
                               existing.spilledSnapshotURL?.lastPathComponent == fileURL.lastPathComponent {
                                self.mutateFailedReportSave(rec.id, bumpSyncRevision: false) { row in
                                    row.snapshotCorrupted = rec.snapshotCorrupted
                                    if rec.snapshotCorrupted {
                                        row.lastRetryErrorKey = Self.corruptedSnapshotWarningKey
                                    } else if row.lastRetryErrorKey == Self.corruptedSnapshotWarningKey {
                                        row.lastRetryErrorKey = nil
                                    }
                                }
                            } else if existing.snapshot.isEmpty,
                                      existing.pendingUnindexedSpillURL == nil,
                                      existing.snapshotDigestSHA256 == rec.snapshotDigestSHA256,
                                      existing.snapshotByteSize == rec.snapshotByteSize,
                                      !rec.snapshotCorrupted {
                                self.mutateFailedReportSave(rec.id, bumpSyncRevision: false) { row in
                                    row.spilledSnapshotURL = fileURL
                                    row.storageGeneration = rec.effectiveStorageGeneration
                                    row.committedSpillGeneration = rec.effectiveStorageGeneration
                                    row.snapshotCorrupted = false
                                    if row.lastRetryErrorKey == Self.corruptedSnapshotWarningKey {
                                        row.lastRetryErrorKey = nil
                                    }
                                }
                            }
                        }
                        continue
                    }
                    // H25-15: Reconstruct the original failure draft WITHOUT calling
                    // `ErrorFeedback.capture` so restarting never records fabricated errors!
                    let restoredIncident = rec.persistedIncident ?? ErrorIncident(
                        kind: .fileSave,
                        source: .app,
                        phase: .failed,
                        error: nil,
                        environment: [:],
                        settings: [:],
                        stage: rec.isArchivedOldestDraft ? ErrorIncident.Stage.archiveSaveRestored : ErrorIncident.Stage.reportSaveRestored
                    )
                    let restoredDraft = IncidentDraft(restoredIncident)
                    restoredDraft.includeDocument = false
                    restoredDraft.materialContext = nil
                    restoredDraft.includeDiagnostics = rec.includeFailureDiagnostics

                    var restored = FailedReportSave(
                        id: rec.id,
                        originIncidentID: rec.originIncidentID,
                        originNotesRevision: rec.originNotesRevision,
                        originDiagnosticsRevision: rec.originDiagnosticsRevision,
                        originDiagnosticsContentRevision: rec.originDiagnosticsContentRevision,
                        originSaveRequestID: rec.originSaveRequestID,
                        snapshot: "",
                        snapshotDigestSHA256: rec.snapshotDigestSHA256,
                        snapshotByteSize: rec.snapshotByteSize,
                        spilledSnapshotURL: fileURL,
                        defaultFilename: rec.defaultFilename,
                        isArchivedOldestDraft: rec.isArchivedOldestDraft,
                        needsMaterialReassembly: rec.needsMaterialReassembly,
                        expectedMaterialEditRevision: rec.expectedMaterialEditRevision,
                        expectedPersistentMaterialVersionDigest: rec.expectedPersistentMaterialVersionDigest,
                        unverifiableMaterialBaseline: rec.unverifiableMaterialBaseline,
                        parentNotesAtFailure: rec.parentNotesAtFailure,
                        parentIncludeDiagnosticsAtFailure: rec.parentIncludeDiagnosticsAtFailure,
                        materialsDriftDetected: rec.materialsDriftDetected,
                        materialReadFailed: rec.materialReadFailed,
                        snapshotCorrupted: rec.snapshotCorrupted,
                        lastRetryErrorKey: rec.lastRetryErrorKey,
                        error: nil,
                        failureDraft: restoredDraft,
                        includeFailureDiagnostics: rec.includeFailureDiagnostics
                    )
                    restored.storageGeneration = rec.effectiveStorageGeneration
                    restored.committedSpillGeneration = rec.effectiveStorageGeneration
                    restored.metadataRevision = rec.effectiveMetadataRevision
                    if rec.isOverflow {
                        self.overflowFailedReportSaves.append(restored)
                    } else {
                        self.failedReportSaves.append(restored)
                    }
                }
                while self.failedReportSaves.count > 8 {
                    self.overflowFailedReportSaves.append(self.failedReportSaves.removeFirst())
                }
                while self.failedReportSaves.count < 8 && !self.overflowFailedReportSaves.isEmpty {
                    self.failedReportSaves.insert(self.overflowFailedReportSaves.removeLast(), at: 0)
                }
                // H-08: Recompute aggregate corruption warning AFTER refreshing existing rows so
                // both valid->damaged and damaged->repaired rescans update the banner immediately!
                self.hasCorruptedFailedSaveWarning = corruptedDetected || self.allFailedReportSaves.contains { $0.snapshotCorrupted }
                for (failedURL, err, expectedID) in cleanupErrors {
                    self.recordFailedSpillCleanupFailure(url: failedURL, error: err, expectedIdentity: expectedID)
                }
                // H30-01 & H33-15: Reconcile any persisted material drafts saved on quit that are
                // not already claimed by active/archived drafts or failed-save rows so users can
                // restore or discard them and reclaim shared 64 MiB quota.
                self.reconcileRecoveredUnsentMaterialDraftsOnLaunch(
                    priorDiscardReconciliationFailed: priorDiscardReconciliationFailed
                ) {
                    completion?()
                }
            }
        }
    }

    /// Live ownership set computed on `@MainActor` both before AND after async material scans so
    /// a draft restored while a scan was pending can never reappear under earlier-session materials (H33-01).
    private func currentClaimedMaterialIncidentIDs() -> Set<UUID> {
        var claimed = Set<UUID>()
        claimed.insert(trackingIncident.id)
        for archived in previousDrafts { claimed.insert(archived.id) }
        // H32-03: Only exclude a failed report save's incident ID when that row actually owns
        // material reassembly (`needsMaterialReassembly == true`).
        for failed in failedReportSaves where failed.needsMaterialReassembly {
            claimed.insert(failed.originIncidentID)
        }
        for overflow in overflowFailedReportSaves where overflow.needsMaterialReassembly {
            claimed.insert(overflow.originIncidentID)
        }
        claimed.formUnion(FeedbackMaterialWindow.activeWindowIncidentIDs)
        claimed.formUnion(FeedbackMaterialWindow.preservedStateIncidentIDs)
        return claimed
    }

    func dismissRecoveredDraftsScanFailure() {
        recoveredDraftsScanFailure = nil
    }

    func revealFailedSavesFolder() {
        let dir = Self.failedSaveSpillDirectory
        if let hook = revealFailedSavesFolderForTesting {
            hook(dir)
            return
        }
        let opened = openFailedSavesFolderHandlerForTesting?(dir) ?? NSWorkspace.shared.open(dir)
        guard !opened else { return }
        // R53 Host F-04: Never silently discard Finder-open failure; retain the inventory recovery
        // surface and present an actionable retry, safe path-copy alternative, and contextual report.
        let incident = ErrorFeedback.capture(
            .link,
            reason: .operationFailed,
            stage: "reveal-failed-saves-folder",
            useCachedPreferences: true
        )
        let copyPathAction: () -> Void = { [weak self] in
            let copied: Bool
            if let hook = self?.copyFailedSavesFolderPathForTesting {
                copied = hook(dir)
            } else {
                copied = DocumentPathClipboard.copy(dir, to: .general)
            }
            if !copied {
                DocumentFinderReveal.presentSelectablePathFallback(for: dir)
            }
        }
        ErrorFeedback.present(
            incident,
            guidance: DocumentFinderReveal.finderGuidanceKey,
            recoveryTitle: "Try Again",
            recovery: { [weak self] in
                self?.revealFailedSavesFolder()
            },
            secondaryRecoveryTitle: "Copy Document Path",
            secondaryRecovery: copyPathAction
        )
    }

    func reportFailedSaveInventoryFailure(review: Bool) {
        guard let failure = failedSaveInventoryFailure else { return }
        failure.failureDraft.includeDiagnostics = failure.includeDiagnostics
        if let handler = discardFailureReportHandlerForTesting {
            handler(failure.failureDraft, review)
            return
        }
        ErrorFeedback.report(failure.failureDraft, review: review, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    func failedSaveInventoryFailureDiagnosticsBinding() -> Binding<Bool> {
        Binding(
            get: { self.failedSaveInventoryFailure?.includeDiagnostics ?? true },
            set: { newValue in
                self.failedSaveInventoryFailure?.includeDiagnostics = newValue
                self.failedSaveInventoryFailure?.failureDraft.includeDiagnostics = newValue
            }
        )
    }

    func reportRecoveredDraftsScanFailure(review: Bool) {
        guard let failure = recoveredDraftsScanFailure else { return }
        failure.failureDraft.includeDiagnostics = failure.includeDiagnostics
        if let handler = discardFailureReportHandlerForTesting {
            handler(failure.failureDraft, review)
            return
        }
        ErrorFeedback.report(failure.failureDraft, review: review, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    func dismissRecoveredDraftDiscardFailure(_ incidentID: UUID) {
        recoveredDraftDiscardFailures.removeValue(forKey: incidentID)
    }

    func reportRecoveredDraftDiscardFailure(_ incidentID: UUID, review: Bool) {
        guard let failure = recoveredDraftDiscardFailures[incidentID] else { return }
        failure.failureDraft.includeDiagnostics = failure.includeDiagnostics
        if let handler = discardFailureReportHandlerForTesting {
            handler(failure.failureDraft, review)
            return
        }
        ErrorFeedback.report(failure.failureDraft, review: review, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    func recoveredDraftDiscardFailureDiagnosticsBinding(for incidentID: UUID) -> Binding<Bool> {
        Binding(
            get: { self.recoveredDraftDiscardFailures[incidentID]?.includeDiagnostics ?? true },
            set: { newValue in
                self.recoveredDraftDiscardFailures[incidentID]?.includeDiagnostics = newValue
                self.recoveredDraftDiscardFailures[incidentID]?.failureDraft.includeDiagnostics = newValue
            }
        )
    }

    /// Scans material spill storage for unclaimed drafts saved in earlier sessions (e.g., >24 MiB
    /// drafts spilled cleanly on quit with no attachment job or failed report save) (H30-01),
    /// rejecting obsolete scan generations and recomputing live ownership at completion (H33-01),
    /// and preserving known rows + exposing contextual retry/report on partial/failed scans (H33-15).
    func reconcileRecoveredUnsentMaterialDraftsOnLaunch(
        reconcileDiscardTransactions: Bool = false,
        priorDiscardReconciliationFailed: Bool = false,
        completion: (() -> Void)? = nil
    ) {
        recoveredDraftScanGeneration &+= 1
        let scanGeneration = recoveredDraftScanGeneration
        let runScan: (Bool) -> Void = { [weak self] effectiveDiscardReconFailed in
            guard let self else {
                completion?()
                return
            }
            guard self.recoveredDraftScanGeneration == scanGeneration else {
                completion?()
                return
            }
            let excluded = self.currentClaimedMaterialIncidentIDs()
            FeedbackMaterialWindow.scanUnclaimedSpillDraftsDetailedAsync(excluding: excluded) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard let self else {
                        completion?()
                        return
                    }
                    guard self.recoveredDraftScanGeneration == scanGeneration else {
                        completion?()
                        return
                    }
                    let liveClaimed = self.currentClaimedMaterialIncidentIDs()
                    let filteredIncoming = result.summaries.filter { !liveClaimed.contains($0.incidentID) }
                    if result.status == .partialOrFailed || effectiveDiscardReconFailed {
                        var mergedByID: [UUID: FeedbackMaterialWindow.RecoveredSpillDraftSummary] = [:]
                        for existing in self.recoveredUnsentDrafts where !liveClaimed.contains(existing.incidentID) {
                            mergedByID[existing.incidentID] = existing
                        }
                        for incoming in filteredIncoming {
                            mergedByID[incoming.incidentID] = incoming
                        }
                        self.recoveredUnsentDrafts = mergedByID.values.sorted { lhs, rhs in
                            if lhs.latestModifiedAt != rhs.latestModifiedAt {
                                return lhs.latestModifiedAt > rhs.latestModifiedAt
                            }
                            return lhs.incidentID.uuidString < rhs.incidentID.uuidString
                        }
                        let err = result.error ?? NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                        let incident = ErrorFeedback.capture(
                            .fileRead,
                            error: err,
                            reason: .operationFailed,
                            stage: "material-spill-scan",
                            useCachedPreferences: true
                        )
                        let draft = IncidentDraft(incident)
                        draft.includeDocument = false
                        draft.materialContext = nil
                        let priorInclude = self.recoveredDraftsScanFailure?.includeDiagnostics ?? true
                        draft.includeDiagnostics = priorInclude
                        self.recoveredDraftsScanFailure = RecoveredDraftsScanFailure(
                            failureDraft: draft,
                            includeDiagnostics: priorInclude
                        )
                    } else {
                        self.recoveredUnsentDrafts = filteredIncoming
                        self.recoveredDraftsScanFailure = nil
                    }
                    completion?()
                }
            }
        }
        if reconcileDiscardTransactions {
            FeedbackMaterialWindow.reconcileInterruptedDiscardTransactionsWithResultAsync { [weak self] hadIncomplete in
                Task { @MainActor [weak self] in
                    guard self != nil else {
                        completion?()
                        return
                    }
                    runScan(priorDiscardReconciliationFailed || hadIncomplete)
                }
            }
        } else {
            runScan(priorDiscardReconciliationFailed)
        }
    }

    private func settlePendingRecoveredDraftRetryCompletions(for incidentID: UUID, succeeded: Bool) {
        guard let callbacks = pendingRecoveredDraftRetryCompletionsByID.removeValue(forKey: incidentID),
              !callbacks.isEmpty else { return }
        for cb in callbacks {
            cb(succeeded)
        }
    }

    /// Marks earlier-session recovered draft loading completed once matching disk bytes are adopted
    /// (or confirmed absent for fresh non-persisted drafts), transitioning status to restored ONLY
    /// for the matching active draft (R41 F-16, R42 Host F-07).
    func markRecoveredDraftLoadCompleted(for incidentID: UUID, wasEmpty: Bool = false) {
        activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: incidentID)?.cancel()
        if wasEmpty && expectedPersistedRecoveryDraftIDs.contains(incidentID) {
            // R42 Host F-07: Restoring a listed saved draft whose files disappeared externally
            // must NOT claim "Previous draft restored." — keep local edits and surface missing-draft recovery.
            recordRecoveredDraftLoadFailure(
                for: incidentID,
                error: CocoaError(.fileReadNoSuchFile),
                isMissingDraft: true
            )
            return
        }
        let wasLoading = loadingRecoveredDraftIDs.remove(incidentID) != nil
        expectedPersistedRecoveryDraftIDs.remove(incidentID)
        recoveredDraftLoadFailures.removeValue(forKey: incidentID)
        dismissedRecoveredDraftLoadFailures.removeValue(forKey: incidentID)
        recoveredDraftConflictsByID.removeValue(forKey: incidentID)
        recoveredDraftFailureIncludeDiagnosticsByID.removeValue(forKey: incidentID)
        if wasLoading && trackingIncident.id == incidentID {
            setManagedStatusKey("Previous draft restored.")
        }
        settlePendingRecoveredDraftRetryCompletions(for: incidentID, succeeded: true)
    }

    /// R46 Host F-02 & F-05: Transitions a recovered draft out of loading into an explicit
    /// version-choice state when multiple distinct versions exist on disk, keeping report exports
    /// locked until the user chooses a version and offering a direct Resolve Drafts… action.
    func markRecoveredDraftRequiresVersionChoice(
        for incidentID: UUID,
        versionCount: Int,
        hasDamagedSibling: Bool
    ) {
        activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: incidentID)?.cancel()
        let wasLoading = loadingRecoveredDraftIDs.remove(incidentID) != nil
        let hadPriorConflict = recoveredDraftConflictsByID[incidentID] != nil
        let wasExpectedPersisted = expectedPersistedRecoveryDraftIDs.contains(incidentID)
        guard wasLoading || hadPriorConflict || wasExpectedPersisted else {
            settlePendingRecoveredDraftRetryCompletions(for: incidentID, succeeded: false)
            return
        }
        guard trackingIncident.id == incidentID
            || previousDrafts.contains(where: { $0.id == incidentID }) else {
            settlePendingRecoveredDraftRetryCompletions(for: incidentID, succeeded: false)
            return
        }
        recoveredDraftLoadFailures.removeValue(forKey: incidentID)
        dismissedRecoveredDraftLoadFailures.removeValue(forKey: incidentID)
        let resolvedVersionCount = (versionCount <= 1 && hasDamagedSibling) ? 1 : max(2, versionCount)
        let messageKey = (resolvedVersionCount == 1 && hasDamagedSibling)
            ? "A saved copy of this draft was loaded, but another saved copy on disk could not be read. Resolve the damaged copy before sending or exporting."
            : "Multiple saved versions of this draft exist on disk. Keep both versions, choose a saved version to restore, or keep what is currently shown."
        recoveredDraftConflictsByID[incidentID] = RecoveredDraftConflict(
            incidentID: incidentID,
            versionCount: resolvedVersionCount,
            hasDamagedSibling: hasDamagedSibling,
            messageKey: messageKey
        )
        if trackingIncident.id == incidentID {
            setManagedStatusKey(messageKey)
        }
        settlePendingRecoveredDraftRetryCompletions(for: incidentID, succeeded: false)
    }

    /// R46 Host F-02 & F-05: Opens or focuses the materials window for `incidentID` so the user
    /// can choose among conflicting saved draft versions directly from the report banner.
    func resolveRecoveredDraftConflict(for incidentID: UUID? = nil) {
        let targetID = incidentID ?? trackingIncident.id
        guard !isDiscardingDraft,
              let matDraft = liveMaterialDraft(for: targetID) else { return }
        if FeedbackMaterialWindow.focusAndResolveSpillConflictIfOpen(for: targetID) {
            return
        }
        if let hook = openMaterialsWindowHandlerForTesting {
            hook(matDraft)
        } else if !FeedbackPanelStyle.isRunningUnderXCTest {
            FeedbackMaterialWindow.show(matDraft)
        }
    }

    /// Records a disk read failure (or missing-file failure) for an earlier-session recovered draft
    /// so the parent never shows false restoration success and preserves per-incident diagnostics
    /// opt-out across retries (R41 F-16, R42 Host F-07, F-13).
    func recordRecoveredDraftLoadFailure(for incidentID: UUID, error: Error?, isMissingDraft: Bool = false) {
        activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: incidentID)?.cancel()
        let wasLoading = loadingRecoveredDraftIDs.remove(incidentID) != nil
        let isRelevant = wasLoading
            || trackingIncident.id == incidentID
            || previousDrafts.contains(where: { $0.id == incidentID })
        guard isRelevant else { return }
        recoveredDraftConflictsByID.removeValue(forKey: incidentID)
        let priorInclude = recoveredDraftFailureIncludeDiagnosticsByID[incidentID]
            ?? recoveredDraftLoadFailures[incidentID]?.includeDiagnostics
            ?? dismissedRecoveredDraftLoadFailures[incidentID]?.includeDiagnostics
            ?? true
        dismissedRecoveredDraftLoadFailures.removeValue(forKey: incidentID)
        let incident = ErrorFeedback.capture(
            .fileRead,
            error: error,
            reason: isMissingDraft ? .resourceUnavailable : .operationFailed,
            stage: "material-spill-restore",
            useCachedPreferences: true
        )
        let failureDraft = IncidentDraft(incident)
        failureDraft.includeDocument = false
        failureDraft.materialContext = nil
        failureDraft.includeDiagnostics = priorInclude
        let msgKey = isMissingDraft
            ? "The previously saved draft file could not be found on disk. Any new edits you typed were kept. Rescan saved drafts or report this problem."
            : "Could not load the previously saved draft from disk. The report shown may be incomplete. Try again or report this problem."
        recoveredDraftLoadFailures[incidentID] = RecoveredDraftLoadFailure(
            incidentID: incidentID,
            messageKey: msgKey,
            failureDraft: failureDraft,
            includeDiagnostics: priorInclude,
            isMissingDraft: isMissingDraft
        )
        if trackingIncident.id == incidentID {
            setManagedStatusKey(msgKey)
        }
        settlePendingRecoveredDraftRetryCompletions(for: incidentID, succeeded: false)
    }

    /// Updates and remembers per-incident diagnostics consent on a recovered-draft load failure
    /// banner across retries until recovery or explicit dismissal (R42 Host F-13).
    func setRecoveredDraftLoadFailureIncludeDiagnostics(_ include: Bool, for incidentID: UUID? = nil) {
        let targetID = incidentID ?? trackingIncident.id
        recoveredDraftFailureIncludeDiagnosticsByID[targetID] = include
        recoveredDraftLoadFailures[targetID]?.includeDiagnostics = include
        recoveredDraftLoadFailures[targetID]?.failureDraft.includeDiagnostics = include
    }

    func dismissRecoveredDraftLoadFailure(for incidentID: UUID? = nil) {
        let targetID = incidentID ?? trackingIncident.id
        if let activeFailure = recoveredDraftLoadFailures.removeValue(forKey: targetID) {
            // R61 H-F09: Hiding the full failure alert banner does NOT make the partial working
            // draft complete. Retain the unresolved-recovery marker (and expected persisted ID)
            // so Save Incomplete Copy…, copy/save disclosures, and an accessible Retry control
            // stay active until retry succeeds or the user explicitly chooses the current copy.
            dismissedRecoveredDraftLoadFailures[targetID] = activeFailure
        }
        if trackingIncident.id == targetID,
           statusKey == "Could not load the previously saved draft from disk. The report shown may be incomplete. Try again or report this problem."
            || statusKey == "The previously saved draft file could not be found on disk. Any new edits you typed were kept. Rescan saved drafts or report this problem." {
            setManagedStatusKey("Previously saved draft was not loaded. The report shown may be incomplete. Retry loading or keep using this copy.")
        }
    }

    /// Explicit user decision to proceed with only the current working draft copy when an earlier
    /// saved draft could not be loaded from disk, clearing the incomplete-copy state (R61 H-F09).
    func acceptCurrentDraftWithoutRecoveredDiskCopy(for incidentID: UUID? = nil) {
        let targetID = incidentID ?? trackingIncident.id
        recoveredDraftLoadFailures.removeValue(forKey: targetID)
        dismissedRecoveredDraftLoadFailures.removeValue(forKey: targetID)
        recoveredDraftFailureIncludeDiagnosticsByID.removeValue(forKey: targetID)
        expectedPersistedRecoveryDraftIDs.remove(targetID)
        if trackingIncident.id == targetID,
           statusKey == "Previously saved draft was not loaded. The report shown may be incomplete. Retry loading or keep using this copy."
            || statusKey == "Could not load the previously saved draft from disk. The report shown may be incomplete. Try again or report this problem."
            || statusKey == "The previously saved draft file could not be found on disk. Any new edits you typed were kept. Rescan saved drafts or report this problem." {
            setManagedStatusKey(nil)
        }
    }

    func reportRecoveredDraftLoadFailure(for incidentID: UUID? = nil, review: Bool) {
        let targetID = incidentID ?? trackingIncident.id
        guard let failure = recoveredDraftLoadFailures[targetID] else { return }
        failure.failureDraft.includeDiagnostics = failure.includeDiagnostics
        if review {
            ErrorFeedback.showDraft(failure.failureDraft, failed: false)
        } else {
            ErrorFeedback.report(failure.failureDraft, failure: { ErrorFeedback.showDraft($0, failed: true) })
        }
    }

    /// Starts a bounded off-main recovered-draft read with per-attempt generation fencing and
    /// watchdog timeout so stalled filesystems return to a recoverable error state (R42 Host F-07, F-08).
    private func startBoundedRecoveredDraftRead(
        for targetID: UUID,
        loadGen: UInt64,
        restoreBaselineNotesRev: UInt64,
        restoreBaselineDiagToggleRev: UInt64,
        restoreBaselineUserDiagRev: UInt64,
        completion: ((Bool) -> Void)?
    ) {
        activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: targetID)?.cancel()
        var settled = false
        let settleOnce: (Bool) -> Void = { ok in
            guard !settled else { return }
            settled = true
            completion?(ok)
        }
        let timeoutSeconds = max(0.05, Self.recoveredDraftReadTimeoutForTesting ?? FeedbackMaterialWindow.busyOperationTimeout)
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else {
                    settleOnce(false)
                    return
                }
                guard self.recoveredDraftLoadGenerationByID[targetID] == loadGen,
                      self.loadingRecoveredDraftIDs.contains(targetID) else {
                    settleOnce(false)
                    return
                }
                self.activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: targetID)
                // Advance generation so any late completion from the stalled worker is fenced out.
                self.recoveredDraftLoadGenerationByID[targetID, default: 0] &+= 1
                let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                self.recordRecoveredDraftLoadFailure(for: targetID, error: timeoutErr)
                settleOnce(false)
            }
        }
        activeRecoveredDraftLoadWatchdogsByID[targetID] = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)

        FeedbackMaterialWindow.readRecoveredDraftStateResultAsync(for: targetID) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else {
                    settleOnce(false)
                    return
                }
                guard self.recoveredDraftLoadGenerationByID[targetID] == loadGen else {
                    settleOnce(false)
                    return
                }
                self.activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: targetID)?.cancel()
                switch result {
                case .loaded(let recoveredState, let hasDamagedSibling):
                    let applied = self.applyLoadedRecoveredDraftState(
                        recoveredState,
                        for: targetID,
                        restoreBaselineNotesRev: restoreBaselineNotesRev,
                        restoreBaselineDiagToggleRev: restoreBaselineDiagToggleRev,
                        restoreBaselineUserDiagRev: restoreBaselineUserDiagRev,
                        deferCompletionForDamagedSibling: hasDamagedSibling
                    )
                    if hasDamagedSibling {
                        // R47 Host F-02: Hydrate the readable copy without reporting a clean
                        // restore; retain an explicit partial-recovery warning and Resolve/Retry
                        // actions until the damaged sibling is inspected or discarded.
                        self.markRecoveredDraftRequiresVersionChoice(
                            for: targetID,
                            versionCount: 1,
                            hasDamagedSibling: true
                        )
                        settleOnce(false)
                    } else {
                        settleOnce(applied)
                    }
                case .multipleCandidates(let count, let hasDamagedSibling):
                    self.markRecoveredDraftRequiresVersionChoice(
                        for: targetID,
                        versionCount: count,
                        hasDamagedSibling: hasDamagedSibling
                    )
                    settleOnce(false)
                case .empty:
                    let wasExpectedPersisted = self.expectedPersistedRecoveryDraftIDs.contains(targetID)
                    self.markRecoveredDraftLoadCompleted(for: targetID, wasEmpty: true)
                    settleOnce(!wasExpectedPersisted)
                case .failed(let error):
                    self.recordRecoveredDraftLoadFailure(for: targetID, error: error)
                    settleOnce(false)
                }
            }
        }
    }

    /// Retries loading saved bytes from disk for the active (or specified) recovered draft under a
    /// bounded watchdog while preserving per-incident diagnostics opt-out and local edits, routing
    /// through any open materials editor first so multi-version recovery never silently picks an
    /// older draft (R41 F-16, R42 Host F-01/F-06/F-07/F-08/F-13, R46 Host F-03).
    func retryLoadingRecoveredDraft(for incidentID: UUID? = nil, completion: ((Bool) -> Void)? = nil) {
        let targetID = incidentID ?? trackingIncident.id
        guard !(isDiscardingDraft && discardingIncidentID == targetID) else {
            completion?(false)
            return
        }
        guard trackingIncident.id == targetID || previousDrafts.contains(where: { $0.id == targetID }) else {
            completion?(false)
            return
        }
        switch FeedbackMaterialWindow.retrySpillRestoreIfOpenDetailed(for: targetID) {
        case .started:
            if let existingFailure = recoveredDraftLoadFailures[targetID] ?? dismissedRecoveredDraftLoadFailures[targetID] {
                recoveredDraftFailureIncludeDiagnosticsByID[targetID] = existingFailure.includeDiagnostics
            }
            recoveredDraftLoadFailures.removeValue(forKey: targetID)
            dismissedRecoveredDraftLoadFailures.removeValue(forKey: targetID)
            recoveredDraftConflictsByID.removeValue(forKey: targetID)
            loadingRecoveredDraftIDs.insert(targetID)
            recoveredDraftLoadGenerationByID[targetID, default: 0] &+= 1
            let capturedLoadGen = recoveredDraftLoadGenerationByID[targetID] ?? 1
            if let completion {
                pendingRecoveredDraftRetryCompletionsByID[targetID, default: []].append(completion)
            }
            if trackingIncident.id == targetID {
                setManagedStatusKey("Restoring saved draft…")
            }
            activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: targetID)?.cancel()
            let timeoutSeconds = max(0.05, Self.recoveredDraftReadTimeoutForTesting ?? FeedbackMaterialWindow.busyOperationTimeout)
            let watchdog = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.recoveredDraftLoadGenerationByID[targetID] == capturedLoadGen,
                          self.loadingRecoveredDraftIDs.contains(targetID) else { return }
                    self.activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: targetID)
                    let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                    self.recordRecoveredDraftLoadFailure(for: targetID, error: timeoutErr)
                }
            }
            activeRecoveredDraftLoadWatchdogsByID[targetID] = watchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)
            return
        case .alreadyInFlight:
            if let completion {
                pendingRecoveredDraftRetryCompletionsByID[targetID, default: []].append(completion)
            }
            return
        case .deferredBehindSave:
            completion?(false)
            return
        case .noOpenWindow:
            break
        }
        // R42 Host F-13: Preserve per-incident diagnostics opt-out across retry attempts.
        if let existingFailure = recoveredDraftLoadFailures[targetID] ?? dismissedRecoveredDraftLoadFailures[targetID] {
            recoveredDraftFailureIncludeDiagnosticsByID[targetID] = existingFailure.includeDiagnostics
        }
        recoveredDraftLoadFailures.removeValue(forKey: targetID)
        dismissedRecoveredDraftLoadFailures.removeValue(forKey: targetID)
        recoveredDraftConflictsByID.removeValue(forKey: targetID)
        loadingRecoveredDraftIDs.insert(targetID)
        recoveredDraftLoadGenerationByID[targetID, default: 0] &+= 1
        let loadGen = recoveredDraftLoadGenerationByID[targetID] ?? 1
        if trackingIncident.id == targetID {
            setManagedStatusKey("Restoring saved draft…")
        }
        let restoreBaselineNotesRev = (trackingIncident.id == targetID) ? notesEditRevision : 0
        let restoreBaselineDiagToggleRev = (trackingIncident.id == targetID) ? diagnosticsEditRevision : 0
        let restoreBaselineUserDiagRev = (trackingIncident.id == targetID) ? userDiagnosticsEditRevision : 0
        startBoundedRecoveredDraftRead(
            for: targetID,
            loadGen: loadGen,
            restoreBaselineNotesRev: restoreBaselineNotesRev,
            restoreBaselineDiagToggleRev: restoreBaselineDiagToggleRev,
            restoreBaselineUserDiagRev: restoreBaselineUserDiagRev,
            completion: completion
        )
    }

    /// R44 Host F-02 & R50 Host F-01: Performs a fresh bounded readback and bracketing `lstat`
    /// verification against `expectedBytes` after every real atomic report publication — even when
    /// `writeAtomicWithExpectation` returned a non-nil revision — returning the freshly verified
    /// stable file revision or `nil` if the destination changed or vanished.
    private static func verifyPublishedReportRevision(
        at url: URL,
        expectedBytes: Data,
        returnedRevision: BoundedFileReader.FileRevisionSnapshot?
    ) -> BoundedFileReader.FileRevisionSnapshot? {
        PrivateFileWriter.verifyPublishedBytesAndRevision(
            at: url,
            expectedData: expectedBytes,
            returnedRevision: returnedRevision
        )
    }

    /// R43 Host F-04 & R44 Host F-05: Rescans saved drafts while explicitly re-probing the active
    /// missing recovered draft ID. Enters the parent's loading state ONLY when a real bounded
    /// restore probe actually started (with a parent watchdog attached); if the materials window is
    /// currently busy saving, retains the retryable failure instead of stranding the editor.
    func rescanMissingRecoveredDraft(for incidentID: UUID? = nil, completion: ((Bool) -> Void)? = nil) {
        let targetID = incidentID ?? trackingIncident.id
        reconcileRecoveredUnsentMaterialDraftsOnLaunch()
        switch FeedbackMaterialWindow.retrySpillRestoreIfOpenDetailed(for: targetID) {
        case .started:
            if let existingFailure = recoveredDraftLoadFailures[targetID] ?? dismissedRecoveredDraftLoadFailures[targetID] {
                recoveredDraftFailureIncludeDiagnosticsByID[targetID] = existingFailure.includeDiagnostics
            }
            recoveredDraftLoadFailures.removeValue(forKey: targetID)
            dismissedRecoveredDraftLoadFailures.removeValue(forKey: targetID)
            recoveredDraftConflictsByID.removeValue(forKey: targetID)
            loadingRecoveredDraftIDs.insert(targetID)
            recoveredDraftLoadGenerationByID[targetID, default: 0] &+= 1
            let capturedLoadGen = recoveredDraftLoadGenerationByID[targetID] ?? 1
            if trackingIncident.id == targetID {
                setManagedStatusKey("Restoring saved draft…")
            }
            activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: targetID)?.cancel()
            let timeoutSeconds = max(0.05, Self.recoveredDraftReadTimeoutForTesting ?? FeedbackMaterialWindow.busyOperationTimeout)
            let watchdog = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.recoveredDraftLoadGenerationByID[targetID] == capturedLoadGen,
                          self.loadingRecoveredDraftIDs.contains(targetID) else { return }
                    self.activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: targetID)
                    let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                    self.recordRecoveredDraftLoadFailure(for: targetID, error: timeoutErr)
                }
            }
            activeRecoveredDraftLoadWatchdogsByID[targetID] = watchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)
            completion?(true)
            return
        case .alreadyInFlight:
            completion?(true)
            return
        case .deferredBehindSave:
            // Materials window is currently flushing a close/spill write: do NOT enter loading
            // state with no probe attached; keep the failure retryable and report actions enabled.
            completion?(false)
            return
        case .noOpenWindow:
            retryLoadingRecoveredDraft(for: targetID, completion: completion)
        }
    }

    /// Adopts recovered notes/diagnostics metadata loaded from a spilled `FeedbackMaterialWindow`
    /// back into the parent store — updating EITHER the active draft OR a matching archived draft
    /// when the user switched reports before recovery finished, gating discard checks strictly on
    /// the target incident and rebasing locally edited fields above loaded disk revisions
    /// (`H32-02`, `H-05`, `H-06`, `R41 F-16`, `R42 Host F-01`, `R42 Host F-06`, `R43 Host F-05`).
    @discardableResult
    func adoptRecoveredMaterialMetadataIfUnedited(
        from recoveredDraft: IncidentDraft,
        statusKeyOverride: String? = nil,
        deferCompletionForDamagedSibling: Bool = false
    ) -> Bool {
        let targetID = recoveredDraft.incident.id
        guard !(isDiscardingDraft && discardingIncidentID == targetID) else { return false }
        let maxRev = max(
            recoveredDraft.textEditRevision,
            max(recoveredDraft.diagnosticsEditRevision, recoveredDraft.diagnosticsContentRevision)
        )
        ErrorFeedback.rebaseEditRevision(for: targetID, atLeast: maxRev)
        activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: targetID)?.cancel()
        let wasLoadingRecovered = deferCompletionForDamagedSibling
            ? loadingRecoveredDraftIDs.contains(targetID)
            : (loadingRecoveredDraftIDs.remove(targetID) != nil)
        let hadRecoveredConflict = deferCompletionForDamagedSibling
            ? (recoveredDraftConflictsByID[targetID] != nil)
            : (recoveredDraftConflictsByID.removeValue(forKey: targetID) != nil)
        if !deferCompletionForDamagedSibling {
            expectedPersistedRecoveryDraftIDs.remove(targetID)
        }
        recoveredDraftLoadFailures.removeValue(forKey: targetID)
        dismissedRecoveredDraftLoadFailures.removeValue(forKey: targetID)
        recoveredDraftFailureIncludeDiagnosticsByID.removeValue(forKey: targetID)
        let localEdits = localEditsDuringRecoveryByID.removeValue(forKey: targetID) ?? LocalRecoveredDraftEditFlags()
        if trackingIncident.id == targetID {
            isRestoringOrResetting = true
            isApplyingGeneratedDiagnostics = true
            var rebasedLocalField = false
            if localEdits.editedNotes {
                notesEditRevision = ErrorFeedback.nextEditRevision(for: targetID)
                rebasedLocalField = true
            } else if recoveredDraft.textEditRevision > notesEditRevision {
                notes = recoveredDraft.notes
                notesEditRevision = recoveredDraft.textEditRevision
            }
            if localEdits.editedDiagnosticsToggle {
                diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: targetID)
                explicitDiagnosticsChoice = true
                FeedbackMaterialWindow.recordLiveSessionDiagnosticsToggle(
                    for: targetID,
                    includeDiagnostics: includeDiagnostics,
                    revision: diagnosticsEditRevision
                )
                rebasedLocalField = true
            } else if recoveredDraft.diagnosticsEditRevision > diagnosticsEditRevision {
                includeDiagnostics = recoveredDraft.includeDiagnostics
                diagnosticsEditRevision = recoveredDraft.diagnosticsEditRevision
                explicitDiagnosticsChoice = explicitDiagnosticsChoice || recoveredDraft.explicitDiagnosticsChoice
            }
            if localEdits.editedDiagnosticsContent {
                userDiagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: targetID)
                diagnosticsContentRevision = userDiagnosticsEditRevision
                userEditedDiagnostics = true
                rebasedLocalField = true
            } else if recoveredDraft.diagnosticsContentRevision > diagnosticsContentRevision {
                if let recoveredDiag = recoveredDraft.customDiagnostics {
                    diagnostics = recoveredDiag
                    hasInitializedDiagnostics = true
                    // H-20: Preserve the stored edited flag instead of marking generated diagnostics as user-edited.
                    userEditedDiagnostics = recoveredDraft.userEditedDiagnostics
                    diagnosticsContentRevision = recoveredDraft.diagnosticsContentRevision
                    if recoveredDraft.userEditedDiagnostics {
                        userDiagnosticsEditRevision = max(userDiagnosticsEditRevision, recoveredDraft.diagnosticsContentRevision)
                    }
                } else if !recoveredDraft.userEditedDiagnostics {
                    userEditedDiagnostics = false
                    diagnosticsContentRevision = recoveredDraft.diagnosticsContentRevision
                }
            }
            isApplyingGeneratedDiagnostics = false
            isRestoringOrResetting = false
            if !deferCompletionForDamagedSibling && (wasLoadingRecovered || hadRecoveredConflict) {
                setManagedStatusKey(statusKeyOverride ?? "Previous draft restored.")
            }
            if rebasedLocalField {
                notifyOpenMaterialsWindow()
            }
            // H-20: When a notes-only recovered draft has diagnostics enabled with no edited payload
            // while FeedbackView is already visible, populate fresh diagnostics for the same incident
            // guarded against subsequent edits or draft switches.
            if includeDiagnostics && !userEditedDiagnostics && diagnostics.isEmpty {
                regenerateDiagnosticsIfNeededAfterRecovery(for: targetID)
            }
            if !deferCompletionForDamagedSibling {
                settlePendingRecoveredDraftRetryCompletions(for: targetID, succeeded: true)
            }
            return true
        }
        // H-06 & R42 Host F-01: If the user switched back to another draft (archiving `targetID`)
        // while its recovery probe was still in flight, merge the recovered fields into the
        // archived draft while preserving any local edits typed before the switch!
        if let archivedIdx = previousDrafts.firstIndex(where: { $0.id == targetID }) {
            let archived = previousDrafts[archivedIdx]
            let nextNotes: String
            let nextNotesRev: UInt64
            if localEdits.editedNotes {
                nextNotes = archived.notes
                nextNotesRev = ErrorFeedback.nextEditRevision(for: targetID)
            } else if recoveredDraft.textEditRevision > archived.notesEditRevision {
                nextNotes = recoveredDraft.notes
                nextNotesRev = recoveredDraft.textEditRevision
            } else {
                nextNotes = archived.notes
                nextNotesRev = archived.notesEditRevision
            }
            let nextIncludeDiag: Bool
            let nextDiagRev: UInt64
            let nextExplicitChoice: Bool
            if localEdits.editedDiagnosticsToggle {
                nextIncludeDiag = archived.includeDiagnostics
                nextDiagRev = ErrorFeedback.nextEditRevision(for: targetID)
                nextExplicitChoice = true
                FeedbackMaterialWindow.recordLiveSessionDiagnosticsToggle(
                    for: targetID,
                    includeDiagnostics: nextIncludeDiag,
                    revision: nextDiagRev
                )
            } else {
                let adoptDiagToggle = recoveredDraft.diagnosticsEditRevision > archived.diagnosticsEditRevision
                nextIncludeDiag = adoptDiagToggle ? recoveredDraft.includeDiagnostics : archived.includeDiagnostics
                nextDiagRev = max(archived.diagnosticsEditRevision, recoveredDraft.diagnosticsEditRevision)
                nextExplicitChoice = archived.explicitDiagnosticsChoice || (adoptDiagToggle && recoveredDraft.explicitDiagnosticsChoice)
            }
            var nextDiagnostics = archived.diagnostics
            var nextDiagContentRev = archived.diagnosticsContentRevision
            var nextUserEditedDiag = archived.userEditedDiagnostics
            var nextUserDiagRev = archived.userDiagnosticsEditRevision
            if localEdits.editedDiagnosticsContent {
                nextUserDiagRev = ErrorFeedback.nextEditRevision(for: targetID)
                nextDiagContentRev = nextUserDiagRev
                nextUserEditedDiag = true
            } else if recoveredDraft.diagnosticsContentRevision > archived.diagnosticsContentRevision {
                if let recoveredDiag = recoveredDraft.customDiagnostics {
                    nextDiagnostics = recoveredDiag
                    nextUserEditedDiag = recoveredDraft.userEditedDiagnostics
                    nextDiagContentRev = recoveredDraft.diagnosticsContentRevision
                    if recoveredDraft.userEditedDiagnostics {
                        nextUserDiagRev = max(nextUserDiagRev, recoveredDraft.diagnosticsContentRevision)
                    }
                } else if !recoveredDraft.userEditedDiagnostics {
                    nextUserEditedDiag = false
                    nextDiagContentRev = recoveredDraft.diagnosticsContentRevision
                }
            }
            // R46 Host F-06: Recompute whether untouched generated diagnostics still need
            // population once this archived draft becomes active again, while honoring explicit
            // diagnostics opt-out and deliberately edited empty text.
            let nextNeedsDiagRegen = nextIncludeDiag && !nextUserEditedDiag && nextDiagnostics.isEmpty
            previousDrafts[archivedIdx] = ArchivedDraft(
                incident: archived.incident,
                notes: nextNotes,
                diagnostics: nextDiagnostics,
                includeDiagnostics: nextIncludeDiag,
                notesEditRevision: nextNotesRev,
                diagnosticsEditRevision: nextDiagRev,
                diagnosticsContentRevision: nextDiagContentRev,
                userDiagnosticsEditRevision: nextUserDiagRev,
                explicitDiagnosticsChoice: nextExplicitChoice,
                userEditedDiagnostics: nextUserEditedDiag,
                needsDiagnosticsRegeneration: nextNeedsDiagRegen,
                archivedAtOrder: archived.archivedAtOrder
            )
            if localEdits.editedNotes || localEdits.editedDiagnosticsToggle || localEdits.editedDiagnosticsContent,
               let syncedDraft = liveMaterialDraft(for: targetID) {
                FeedbackMaterialWindow.syncLiveParentDraftIfOpen(syncedDraft)
            }
            if !deferCompletionForDamagedSibling {
                settlePendingRecoveredDraftRetryCompletions(for: targetID, succeeded: true)
            }
            return true
        }
        settlePendingRecoveredDraftRetryCompletions(for: targetID, succeeded: false)
        return false
    }

    /// Optional test seam for injecting an isolated `UpdateDiagnostics` store during recovery
    /// diagnostics regeneration (R62 H-F07).
    internal var updateDiagnosticsForTesting: UpdateDiagnostics?

    /// R62 H-F06: Pure UI predicate governing `Save Report Only…` / `Copy Report Only`.
    /// Corrupted snapshots must expose only explicit salvage controls (`Save Incomplete Copy…` /
    /// `Copy Incomplete Copy`) rather than report-only actions that always reject them.
    static func shouldOfferReportOnlyRecoveryActions(for failedSave: FailedReportSave) -> Bool {
        !failedSave.snapshotCorrupted && failedSave.needsMaterialReassembly && failedSave.materialReadFailed
    }

    /// Generates fresh base diagnostics for `incidentID` after restoring a notes-only unsent draft
    /// when diagnostics inclusion is enabled and no custom payload exists (H-20, F-10, R62 H-F07).
    func regenerateDiagnosticsIfNeededAfterRecovery(for incidentID: UUID, advanceContentRevision: Bool = false) {
        guard !isDiscardingDraft,
              trackingIncident.id == incidentID,
              includeDiagnostics,
              !userEditedDiagnostics,
              diagnostics.isEmpty else { return }
        let capturedUserDiagRev = userDiagnosticsEditRevision
        let base: String
        let shouldRefreshEnvAsync: Bool
        let capturedLang = AppearancePreference.shared.cachedUILanguage
        let capturedSettings = AppearancePreference.shared.cachedDiagnosticSettings
        let updateDiag = updateDiagnosticsForTesting ?? UpdateDiagnostics.shared
        var latestEnvironment = DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: capturedLang)
        var latestUpdateSummary = updateDiag.cachedSummary()
        func buildRecoveryBase(environment: [String: String], updateSummary: String) -> String {
            let preference = AppearancePreference.shared
            var history = preference.history?.snapshot() ?? SettingsHistorySnapshot()
            if preference.history == nil { history.warning = "history-unavailable-or-incomplete" }
            return FeedbackReport.markdown(
                settings: capturedSettings,
                environment: environment,
                history: history
            ) + updateSummary
        }
        if let customGen = recoveredDiagnosticsGeneratorForTesting {
            base = customGen()
            shouldRefreshEnvAsync = false
        } else {
            base = buildRecoveryBase(environment: latestEnvironment, updateSummary: latestUpdateSummary)
            shouldRefreshEnvAsync = true
        }
        guard trackingIncident.id == incidentID,
              includeDiagnostics,
              !userEditedDiagnostics,
              userDiagnosticsEditRevision == capturedUserDiagRev else { return }
        isApplyingGeneratedDiagnostics = true
        diagnosticRequestGeneration &+= 1
        let capturedDiagGen = diagnosticRequestGeneration
        lastGeneratedDiagnostics = base
        diagnostics = base
        hasInitializedDiagnostics = true
        userEditedDiagnostics = false
        if advanceContentRevision {
            diagnosticsContentRevision = ErrorFeedback.nextEditRevision(for: incidentID)
        }
        isApplyingGeneratedDiagnostics = false
        notifyOpenMaterialsWindow()
        if shouldRefreshEnvAsync {
            DiagnosticEnvironment.refreshAsync(languagePreference: capturedLang) { [weak self] refreshedEnv in
                Task { @MainActor in
                    guard let self else { return }
                    latestEnvironment = refreshedEnv
                    let refreshedBase = buildRecoveryBase(environment: latestEnvironment, updateSummary: latestUpdateSummary)
                    self.replaceAsyncGeneratedDiagnosticsIfUnedited(
                        refreshedBase,
                        expectingIncidentID: incidentID,
                        generation: capturedDiagGen
                    )
                }
            }
            updateDiag.refreshSummaryAsync { [weak self] refreshedUpdate in
                Task { @MainActor in
                    guard let self, refreshedUpdate != latestUpdateSummary else { return }
                    latestUpdateSummary = refreshedUpdate
                    let refreshedBase = buildRecoveryBase(environment: latestEnvironment, updateSummary: latestUpdateSummary)
                    self.replaceAsyncGeneratedDiagnosticsIfUnedited(
                        refreshedBase,
                        expectingIncidentID: incidentID,
                        generation: capturedDiagGen
                    )
                }
            }
        }
    }

    /// Restores an unclaimed persisted general draft by adopting its original UUID so opening
    /// Attach Reproduction Materials recovers the saved spill directly (H30-01, H32-09).
    /// Enforces `maxPreviousDraftCount` unless eviction was explicitly approved.
    @discardableResult
    func restoreRecoveredUnsentDraft(
        _ incidentID: UUID,
        openMaterialsWindow: Bool = true,
        allowEvictingOldest: Bool = false,
        evictingDraftID: UUID? = nil
    ) -> Bool {
        guard !isDiscardingDraft else { return false }
        guard let idx = recoveredUnsentDrafts.firstIndex(where: { $0.incidentID == incidentID }) else {
            return false
        }
        if hasUnsavedEditableContent {
            let remainingAfterDedup = previousDrafts.filter { $0.id != trackingIncident.id }
            if remainingAfterDedup.count >= Self.maxPreviousDraftCount && !allowEvictingOldest {
                return false
            }
        }
        recoveredUnsentDrafts.remove(at: idx)
        recoveredDraftDiscardFailures.removeValue(forKey: incidentID)
        archiveMutationGeneration &+= 1
        if hasUnsavedEditableContent {
            let outgoingOrder = allocateArchiveOrder(preserving: currentDraftArchiveOrder)
            let outgoing = ArchivedDraft(
                incident: trackingIncident,
                notes: notes,
                diagnostics: diagnostics,
                includeDiagnostics: includeDiagnostics,
                notesEditRevision: notesEditRevision,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                userDiagnosticsEditRevision: userDiagnosticsEditRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                userEditedDiagnostics: userEditedDiagnostics,
                archivedAtOrder: outgoingOrder
            )
            previousDrafts.removeAll { $0.id == outgoing.id }
            previousDrafts.insert(outgoing, at: 0)
            if allowEvictingOldest && previousDrafts.count > Self.maxPreviousDraftCount {
                if let evictingDraftID {
                    previousDrafts.removeAll { $0.id == evictingDraftID }
                } else if let oldest = previousDrafts.min(by: { $0.archivedAtOrder < $1.archivedAtOrder }) {
                    previousDrafts.removeAll { $0.id == oldest.id }
                } else {
                    previousDrafts.removeLast()
                }
            }
        }
        isRestoringOrResetting = true
        isApplyingGeneratedDiagnostics = true
        diagnosticRequestGeneration &+= 1
        let restoredLang = languagePreferenceProvider()
        let restoredEnv = DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: restoredLang)
        DiagnosticEnvironment.refreshAsync(languagePreference: restoredLang) { _ in }
        trackingIncident = ErrorIncident.restoredGeneralDraft(id: incidentID, environment: restoredEnv)
        notes = ""
        diagnostics = ""
        includeDiagnostics = true
        notesEditRevision = 0
        diagnosticsEditRevision = 0
        diagnosticsContentRevision = 0
        userDiagnosticsEditRevision = 0
        explicitDiagnosticsChoice = false
        userEditedDiagnostics = false
        currentDraftArchiveOrder = nil
        hasInitializedDiagnostics = false
        lastGeneratedDiagnostics = ""
        operationActionFailure = nil
        recoveredDraftLoadFailures.removeValue(forKey: incidentID)
        dismissedRecoveredDraftLoadFailures.removeValue(forKey: incidentID)
        recoveredDraftConflictsByID.removeValue(forKey: incidentID)
        // R41 F-16 & R42 Host F-01/F-07: Track this restored listed draft as expecting persisted
        // bytes and monitor local edits from the first restore attempt across failures/retries.
        expectedPersistedRecoveryDraftIDs.insert(incidentID)
        localEditsDuringRecoveryByID[incidentID] = LocalRecoveredDraftEditFlags()
        loadingRecoveredDraftIDs.insert(incidentID)
        recoveredDraftLoadGenerationByID[incidentID, default: 0] &+= 1
        let capturedLoadGen = recoveredDraftLoadGenerationByID[incidentID] ?? 1
        setManagedStatusKey("Restoring saved draft…")
        isApplyingGeneratedDiagnostics = false
        isRestoringOrResetting = false
        let matDraft = makeMaterialDraft()
        if openMaterialsWindow {
            if let hook = openMaterialsWindowHandlerForTesting {
                hook(matDraft)
            } else if !FeedbackPanelStyle.isRunningUnderXCTest {
                FeedbackMaterialWindow.show(matDraft)
            }
        }
        // H34-02, H-06, R41 F-08 & R42 Host F-07/F-08: Hydrate persisted parent owner notes/diagnostics
        // under a bounded watchdog when no materials window (or test window hook) takes over hydration.
        if !openMaterialsWindow || (FeedbackPanelStyle.isRunningUnderXCTest && openMaterialsWindowHandlerForTesting == nil) {
            let restoreBaselineNotesRev = notesEditRevision
            let restoreBaselineDiagToggleRev = diagnosticsEditRevision
            let restoreBaselineUserDiagRev = userDiagnosticsEditRevision
            startBoundedRecoveredDraftRead(
                for: incidentID,
                loadGen: capturedLoadGen,
                restoreBaselineNotesRev: restoreBaselineNotesRev,
                restoreBaselineDiagToggleRev: restoreBaselineDiagToggleRev,
                restoreBaselineUserDiagRev: restoreBaselineUserDiagRev,
                completion: nil
            )
        }
        return true
    }

    /// Populates parent report fields from the recorded owner snapshot (`parentOwnerSnapshot()`,
    /// R41 F-08) of a loaded recovery spill without clobbering concurrent or pre-retry local edits.
    @discardableResult
    private func applyLoadedRecoveredDraftState(
        _ recoveredState: FeedbackMaterialWindow.PreservedMaterialState,
        for incidentID: UUID,
        restoreBaselineNotesRev: UInt64,
        restoreBaselineDiagToggleRev: UInt64,
        restoreBaselineUserDiagRev: UInt64,
        deferCompletionForDamagedSibling: Bool = false
    ) -> Bool {
        let targetIncident: ErrorIncident?
        if trackingIncident.id == incidentID {
            targetIncident = trackingIncident
        } else if let archived = previousDrafts.first(where: { $0.id == incidentID }) {
            targetIncident = archived.incident
        } else {
            targetIncident = nil
        }
        guard let targetIncident else {
            loadingRecoveredDraftIDs.remove(incidentID)
            return false
        }
        let ownerSnap = recoveredState.parentOwnerSnapshot()
        let recoveredDraft = IncidentDraft(targetIncident)
        let isStillActive = (trackingIncident.id == incidentID)
        let localFlags = localEditsDuringRecoveryByID[incidentID] ?? LocalRecoveredDraftEditFlags()
        if !localFlags.editedNotes && (!isStillActive || notesEditRevision == restoreBaselineNotesRev) {
            recoveredDraft.restoreNotes(ownerSnap.notes)
            recoveredDraft.textEditRevision = ownerSnap.textEditRevision
        } else {
            if isStillActive {
                recoveredDraft.restoreNotes(notes)
                recoveredDraft.textEditRevision = max(notesEditRevision, ownerSnap.textEditRevision)
            } else {
                recoveredDraft.textEditRevision = ownerSnap.textEditRevision
            }
        }
        if !localFlags.editedDiagnosticsToggle && (!isStillActive || diagnosticsEditRevision == restoreBaselineDiagToggleRev) {
            recoveredDraft.includeDiagnostics = ownerSnap.includeDiagnostics
            recoveredDraft.diagnosticsEditRevision = ownerSnap.diagnosticsEditRevision
            recoveredDraft.explicitDiagnosticsChoice = ownerSnap.explicitDiagnosticsChoice
        } else {
            if isStillActive {
                recoveredDraft.includeDiagnostics = includeDiagnostics
                recoveredDraft.diagnosticsEditRevision = max(diagnosticsEditRevision, ownerSnap.diagnosticsEditRevision)
                recoveredDraft.explicitDiagnosticsChoice = explicitDiagnosticsChoice
            } else {
                recoveredDraft.diagnosticsEditRevision = ownerSnap.diagnosticsEditRevision
            }
        }
        if !localFlags.editedDiagnosticsContent && (!isStillActive || userDiagnosticsEditRevision == restoreBaselineUserDiagRev) {
            recoveredDraft.diagnosticsContentRevision = ownerSnap.diagnosticsContentRevision
            recoveredDraft.userEditedDiagnostics = ownerSnap.userEditedDiagnostics
            recoveredDraft.customDiagnostics = ownerSnap.customDiagnostics
        } else {
            if isStillActive {
                recoveredDraft.diagnosticsContentRevision = max(diagnosticsContentRevision, ownerSnap.diagnosticsContentRevision)
                recoveredDraft.userEditedDiagnostics = userEditedDiagnostics
                recoveredDraft.customDiagnostics = userEditedDiagnostics ? diagnostics : nil
            } else {
                recoveredDraft.diagnosticsContentRevision = ownerSnap.diagnosticsContentRevision
            }
        }
        return adoptRecoveredMaterialMetadataIfUnedited(
            from: recoveredDraft,
            deferCompletionForDamagedSibling: deferCompletionForDamagedSibling
        )
    }

    /// Restores an unclaimed persisted general draft while honoring the 10-draft archive limit
    /// using the same save-or-discard eviction flow as `startNewReportWithEvictionCheck` (H32-09).
    func restoreRecoveredUnsentDraftWithEvictionCheck(
        _ incidentID: UUID,
        openMaterialsWindow: Bool = true,
        completion: ((Bool) -> Void)? = nil
    ) {
        executeWithOldestDraftEvictionCheck(
            guardStillValid: { [weak self] in
                self?.recoveredUnsentDrafts.contains { $0.incidentID == incidentID } ?? false
            },
            statusOnSavedAndCompleted: "Restoring saved draft…",
            commit: { [weak self] allowEvictingOldest, evictingDraftID in
                self?.restoreRecoveredUnsentDraft(
                    incidentID,
                    openMaterialsWindow: openMaterialsWindow,
                    allowEvictingOldest: allowEvictingOldest,
                    evictingDraftID: evictingDraftID
                ) ?? false
            },
            completion: { ok in completion?(ok) }
        )
    }

    /// Explicitly discards an unclaimed persisted general draft's spill files on disk and
    /// reclaims its shared 64 MiB spill quota (H30-01), verifying unclaimed ownership & matching
    /// on-disk inventory without closing any live/archived editor (H33-01), and bounding the
    /// operation with a per-incident deadline, unwind recovery, and row-scoped `ErrorIncident` (H33-16).
    func discardRecoveredUnsentDraft(_ incidentID: UUID, completion: ((Bool) -> Void)? = nil) {
        guard !discardingRecoveredDraftIDs.contains(incidentID) else {
            completion?(false)
            return
        }
        guard let expectedSummary = recoveredUnsentDrafts.first(where: { $0.incidentID == incidentID }) else {
            completion?(false)
            return
        }
        // H-02: Refuse destructive Discard if the scan did not capture a valid `lstat` revision
        // for EVERY listed spill file; require a fresh complete rescan first.
        guard expectedSummary.hasCompleteFileRevisions else {
            let priorIncludeDiag = recoveredDraftDiscardFailures[incidentID]?.includeDiagnostics ?? true
            let incident = ErrorFeedback.capture(
                .fileRead,
                reason: .operationFailed,
                stage: "material-discard",
                useCachedPreferences: true
            )
            let failureDraft = IncidentDraft(incident)
            failureDraft.includeDocument = false
            failureDraft.materialContext = nil
            failureDraft.includeDiagnostics = priorIncludeDiag
            recoveredDraftDiscardFailures[incidentID] = RecoveredDraftDiscardFailure(
                incidentID: incidentID,
                messageKey: "Saved reproduction materials changed on disk. Rescan before discarding.",
                failureDraft: failureDraft,
                includeDiagnostics: priorIncludeDiag,
                requiresRescan: true
            )
            setManagedStatusKey("Saved reproduction materials changed on disk. Rescan before discarding.")
            completion?(false)
            return
        }
        // H33-01: Refuse to discard an incident that is now claimed by a live/archived draft or editor.
        if currentClaimedMaterialIncidentIDs().contains(incidentID) {
            recoveredUnsentDrafts.removeAll { $0.incidentID == incidentID }
            recoveredDraftDiscardFailures.removeValue(forKey: incidentID)
            completion?(false)
            return
        }
        let priorIncludeDiag = recoveredDraftDiscardFailures[incidentID]?.includeDiagnostics ?? true
        recoveredDraftDiscardFailures.removeValue(forKey: incidentID)
        discardingRecoveredDraftIDs.insert(incidentID)

        let attemptID = UUID()
        let timeout = Self.discardOperationTimeout
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      let active = self.activeRecoveredDiscardByIncidentID[incidentID],
                      active.attemptID == attemptID else { return }
                self.activeRecoveredDiscardByIncidentID.removeValue(forKey: incidentID)
                self.discardingRecoveredDraftIDs.remove(incidentID)
                FeedbackMaterialWindow.unwindStalledDiscard(for: incidentID, workerID: active.workerID)
                let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                let incident = ErrorFeedback.capture(
                    .fileRead,
                    error: timeoutErr,
                    reason: .operationFailed,
                    stage: "material-discard",
                    useCachedPreferences: true
                )
                let failureDraft = IncidentDraft(incident)
                failureDraft.includeDocument = false
                failureDraft.materialContext = nil
                failureDraft.includeDiagnostics = priorIncludeDiag
                self.recoveredDraftDiscardFailures[incidentID] = RecoveredDraftDiscardFailure(
                    incidentID: incidentID,
                    messageKey: "Could not discard saved reproduction materials. Try again.",
                    failureDraft: failureDraft,
                    includeDiagnostics: priorIncludeDiag
                )
                self.setManagedStatusKey("Could not discard saved reproduction materials. Try again.")
                completion?(false)
            }
        }
        activeRecoveredDiscardByIncidentID[incidentID] = (attemptID: attemptID, workerID: nil, watchdog: watchdog)

        let workerID = FeedbackMaterialWindow.discardArchivedMaterials(
            for: incidentID,
            isEvictedCleanup: false,
            allowClosingEditor: false,
            expectedUnclaimedDiskInventory: expectedSummary
        ) { [weak self] ok, error in
            Task { @MainActor [weak self] in
                guard let self else {
                    completion?(ok)
                    return
                }
                guard let active = self.activeRecoveredDiscardByIncidentID[incidentID],
                      active.attemptID == attemptID else {
                    // Stale callback after timeout/unwind: ignore completely (H33-16).
                    return
                }
                active.watchdog.cancel()
                self.activeRecoveredDiscardByIncidentID.removeValue(forKey: incidentID)
                self.discardingRecoveredDraftIDs.remove(incidentID)
                if ok {
                    self.recoveredUnsentDrafts.removeAll { $0.incidentID == incidentID }
                    self.recoveredDraftDiscardFailures.removeValue(forKey: incidentID)
                    self.setManagedStatusKey("Saved materials discarded.")
                } else if self.currentClaimedMaterialIncidentIDs().contains(incidentID) {
                    self.recoveredUnsentDrafts.removeAll { $0.incidentID == incidentID }
                    self.recoveredDraftDiscardFailures.removeValue(forKey: incidentID)
                } else {
                    let inventoryChanged = ((error as NSError?)?.userInfo["inventoryChanged"] as? Bool) == true
                    let messageKey = inventoryChanged
                        ? "Saved reproduction materials changed on disk. Rescan before discarding."
                        : "Could not discard saved reproduction materials. Try again."
                    let incident = ErrorFeedback.capture(
                        .fileRead,
                        error: error,
                        reason: .operationFailed,
                        stage: "material-discard",
                        useCachedPreferences: true
                    )
                    let failureDraft = IncidentDraft(incident)
                    failureDraft.includeDocument = false
                    failureDraft.materialContext = nil
                    failureDraft.includeDiagnostics = priorIncludeDiag
                    let cleanupToken = FeedbackMaterialWindow.currentUnclaimedDiscardFailureToken(for: incidentID)
                    self.recoveredDraftDiscardFailures[incidentID] = RecoveredDraftDiscardFailure(
                        incidentID: incidentID,
                        messageKey: messageKey,
                        failureDraft: failureDraft,
                        includeDiagnostics: priorIncludeDiag,
                        requiresRescan: inventoryChanged,
                        cleanupToken: cleanupToken
                    )
                    self.setManagedStatusKey(messageKey)
                }
                completion?(ok)
            }
        }
        if activeRecoveredDiscardByIncidentID[incidentID]?.attemptID == attemptID {
            activeRecoveredDiscardByIncidentID[incidentID]?.workerID = workerID
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        } else {
            watchdog.cancel()
        }
    }

    /// H-11 & R41 F-11: Rescans saved reproduction materials after a stale-revision discard refusal,
    /// refreshing the row inventory, clearing the stale failure, and settling a pre-mutation
    /// obsolete-discard refusal scoped to that attempt once the confirming rescan succeeds!
    func rescanRecoveredUnsentDraftAfterDiscardFailure(_ incidentID: UUID, completion: (() -> Void)? = nil) {
        let priorFailure = recoveredDraftDiscardFailures.removeValue(forKey: incidentID)
        reconcileRecoveredUnsentMaterialDraftsOnLaunch(reconcileDiscardTransactions: true) { [weak self] in
            if let self, self.recoveredDraftsScanFailure == nil, priorFailure?.requiresRescan == true {
                FeedbackMaterialWindow.settlePreMutationUnclaimedDiscardMismatch(
                    for: incidentID,
                    expectedToken: priorFailure?.cleanupToken
                )
            }
            completion?()
        }
    }

    /// F-06: Returns true whenever a failed-save row needs material reassembly and no live parent
    /// owns its origin incident — regardless of whether the failed text snapshot is corrupted!
    func canRestoreLinkedMaterialsForFailedReportSave(_ failedSaveID: UUID) -> Bool {
        guard let failedSave = findFailedReportSave(failedSaveID) else { return false }
        return failedSave.needsMaterialReassembly && !hasLiveParentReportSnapshot(for: failedSave.originIncidentID)
    }

    /// H-09: Opens/restores the linked on-disk spill materials for a failed archive report save
    /// WITHOUT dismissing the failed-save row, so users can inspect and recover both!
    @discardableResult
    func restoreLinkedMaterialsForFailedReportSave(
        _ failedSaveID: UUID,
        openMaterialsWindow: Bool = true
    ) -> Bool {
        guard !isDiscardingDraft,
              let failedSave = findFailedReportSave(failedSaveID),
              failedSave.needsMaterialReassembly else {
            return false
        }
        let originID = failedSave.originIncidentID
        let restoredLang = languagePreferenceProvider()
        let restoredEnv = DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: restoredLang)
        DiagnosticEnvironment.refreshAsync(languagePreference: restoredLang) { _ in }
        let targetIncident = ErrorIncident.restoredGeneralDraft(id: originID, environment: restoredEnv)
        let matDraft = IncidentDraft(targetIncident)
        if let parentNotes = failedSave.parentNotesAtFailure {
            matDraft.restoreNotes(parentNotes)
            matDraft.textEditRevision = failedSave.originNotesRevision
        }
        if let parentInclude = failedSave.parentIncludeDiagnosticsAtFailure {
            matDraft.includeDiagnostics = parentInclude
            matDraft.diagnosticsEditRevision = failedSave.originDiagnosticsRevision
        }
        if let hook = openMaterialsWindowHandlerForTesting {
            hook(matDraft)
        } else if openMaterialsWindow && !FeedbackPanelStyle.isRunningUnderXCTest {
            FeedbackMaterialWindow.show(matDraft)
        }
        return true
    }

    private struct DuplicateSpillVerifyRequest {
        let entryID: UUID
        let attemptToken: UInt64
        let existingStorageGeneration: UInt64
        let replacementStorageGeneration: UInt64
        let existingURL: URL
        let replacementURL: URL
        let incomingSnapshot: String
        let expectedByteSize: Int
        let expectedDigest: String
        let isOverflow: Bool
        let replacementRecord: PersistedFailedSaveRecord
        let strippedReplacementRecord: PersistedFailedSaveRecord
    }

    /// Evicts in-memory snapshot text ONLY from durably persisted, generation-matched rows whenever
    /// resident RAM exceeds `maxFailedSaveInMemoryBytes`, keeping durability independent from RAM
    /// caching while never dropping an active failed-repair incoming snapshot (H28-10, H29-04).
    private func trimFailedSaveInMemoryCacheToBudget() {
        let budget = Self.maxFailedSaveInMemoryBytes
        var total = totalFailedReportSaveInMemoryBytes
        guard total > budget else { return }
        let canEvictRAM: (FailedReportSave) -> Bool = { entry in
            entry.spilledSnapshotURL != nil
                && !entry.hasUnrepairedBrokenSpill
                && entry.committedSpillGeneration == entry.storageGeneration
                && entry.pendingUnindexedSpillURL == nil
                && !entry.isSpillWriteInFlight
                && !entry.snapshot.isEmpty
        }
        for i in overflowFailedReportSaves.indices where total > budget {
            if canEvictRAM(overflowFailedReportSaves[i]) {
                total -= overflowFailedReportSaves[i].inMemorySnapshotBytes
                overflowFailedReportSaves[i].snapshot = ""
            }
        }
        if total > budget && failedReportSaves.count > 1 {
            for i in 0..<(failedReportSaves.count - 1) where total > budget {
                if canEvictRAM(failedReportSaves[i]) {
                    total -= failedReportSaves[i].inMemorySnapshotBytes
                    failedReportSaves[i].snapshot = ""
                }
            }
        }
        if total > budget, !failedReportSaves.isEmpty {
            let lastIdx = failedReportSaves.count - 1
            if canEvictRAM(failedReportSaves[lastIdx]) {
                total -= failedReportSaves[lastIdx].inMemorySnapshotBytes
                failedReportSaves[lastIdx].snapshot = ""
            }
        }
    }

    private func enforceFailedSaveMemoryBudgetAsync(
        obsoleteSpillURLsByEntryID: [UUID: URL] = [:],
        duplicateSpillVerifyRequest: DuplicateSpillVerifyRequest? = nil,
        recoveryToken: UUID? = nil,
        completion: (() -> Void)? = nil
    ) {
        let effectiveRecoveryToken = recoveryToken ?? beginRecoveryPersistenceToken()
        let spillDir = Self.failedSaveSpillDirectory
        struct SpillCandidate {
            let entryID: UUID
            let attemptToken: UInt64
            let storageGeneration: UInt64
            let snapshot: String
            let targetURL: URL
            let obsoleteURL: URL?
            let record: PersistedFailedSaveRecord
            let strippedRecord: PersistedFailedSaveRecord
        }
        var candidates: [SpillCandidate] = []
        var remainingObsolete = obsoleteSpillURLsByEntryID

        // H29-04: Separate durability from the RAM cache budget. Persist EVERY unresolved
        // failed-save snapshot to disk & index before declaring its recovery token durable;
        // RAM eviction happens separately via `trimFailedSaveInMemoryCacheToBudget()` after commit!
        func collectIfNeeded(_ entry: inout FailedReportSave, isOverflow: Bool) {
            guard entry.spilledSnapshotURL == nil,
                  !entry.isSpillWriteInFlight,
                  !entry.snapshot.isEmpty else { return }
            entry.isSpillWriteInFlight = true
            entry.spillAttemptToken &+= 1
            let attemptToken = entry.spillAttemptToken
            let gen = entry.storageGeneration
            let target = spillDir.appendingPathComponent("failed-save-\(entry.id.uuidString)-g\(gen).md")
            let obsolete = remainingObsolete.removeValue(forKey: entry.id)
            let rec = makePersistedRecord(for: entry, spilledFilename: target.lastPathComponent, storageGenerationOverride: gen, isOverflow: isOverflow, stripOversizedParentNotes: false)
            let strippedRec = makePersistedRecord(for: entry, spilledFilename: target.lastPathComponent, storageGenerationOverride: gen, isOverflow: isOverflow, stripOversizedParentNotes: true)
            candidates.append(SpillCandidate(
                entryID: entry.id,
                attemptToken: attemptToken,
                storageGeneration: gen,
                snapshot: entry.snapshot,
                targetURL: target,
                obsoleteURL: obsolete,
                record: rec,
                strippedRecord: strippedRec
            ))
        }

        for i in overflowFailedReportSaves.indices {
            collectIfNeeded(&overflowFailedReportSaves[i], isOverflow: true)
        }
        for i in failedReportSaves.indices {
            collectIfNeeded(&failedReportSaves[i], isOverflow: false)
        }

        guard !candidates.isEmpty || duplicateSpillVerifyRequest != nil else {
            // Remove any obsolete spill files ONLY after index commit if needed.
            let firstObsolete = remainingObsolete.values.first
            persistFailedSaveIndexAsync(
                priorSpillSucceeded: true,
                retiringSpillURLAfterCommit: firstObsolete,
                recoveryToken: effectiveRecoveryToken,
                completion: completion
            )
            return
        }

        let indexGeneration = allocateRecoveryIndexGeneration()
        let existingLocalRecords = buildPersistedFailedSaveIndexSnapshot().entries
        let existingStrippedLocalRecords = buildPersistedFailedSaveIndexSnapshot(stripOversizedParentNotes: true).entries
        let retainedUnreadable = retainedUnreadablePersistedRecords
        let removedIDs = pendingExplicitlyRemovedFailedSaveIDs
        let retiredRecordsToPersist = pendingRetiredFailedSaveRecords
        let indexURL = spillDir.appendingPathComponent(Self.failedSaveIndexFilename)
        let maxIndexBytes = Self.maxFailedSaveIndexBytes
        let customIndexReader = Self.failedSaveIndexReaderForTesting
        let customIndexWriter = Self.failedSaveIndexWriterForTesting
        let customMarkerWriter = Self.failedSavePendingMarkerWriterForTesting
        let customReader = Self.failedSaveSpillReaderForTesting
        let customRemover = Self.failedSaveSpillRemoverForTesting
        let beforeIndexPublish = Self.beforeFailedSaveIndexPublishHookForTesting
        let afterIndexPublishBeforeVerify = Self.afterFailedSaveIndexPublishBeforeVerifyHookForTesting
        let lockTimeout = Self.failedSaveLockTimeoutForTesting ?? 5.0
        let useRealLock = (customIndexReader == nil && customIndexWriter == nil)
        let effectiveRemover = customRemover ?? { try FileManager.default.removeItem(at: $0) }
        let writer = Self.failedSaveSpillWriterForTesting ?? { data, dest in
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try PrivateFileWriter.writeAtomic(data, to: dest)
        }
        var inFlightNames = candidates.map { $0.targetURL.lastPathComponent }
        if let dup = duplicateSpillVerifyRequest {
            inFlightNames.append(dup.existingURL.lastPathComponent)
            inFlightNames.append(dup.replacementURL.lastPathComponent)
        }
        Self.registerInFlightSpillFilenames(inFlightNames, in: spillDir)

        Self.failedSaveSpillIOQueue.async { [weak self] in
            defer { Self.unregisterInFlightSpillFilenames(inFlightNames, in: spillDir) }
            // H27-04 & H27-05: Track EVERY scheduled candidate & duplicate verification request
            // up front so lock timeouts settle ALL rows, never leave `isSpillWriteInFlight` stuck,
            // and never credit durability or drop RAM text until BOTH payload AND index commit!
            var payloadSucceededByEntryID: [UUID: Bool] = Dictionary(uniqueKeysWithValues: candidates.map { ($0.entryID, false) })
            var duplicateOutcome: (request: DuplicateSpillVerifyRequest, finalURL: URL?, repaired: Bool, payloadSucceeded: Bool)? =
                duplicateSpillVerifyRequest.map { ($0, nil, false, false) }
            var newlyWrittenUnindexed: [UUID: PendingUnindexedEntry] = [:]
            var publishedMetadataRevByID: [UUID: UInt64] = [:]
            var committedPendingIDs: [UUID] = []
            var committedPendingByID: [UUID: (url: URL, generation: UInt64)] = [:]
            var unverifiedPendingIDs: [UUID] = []
            var unverifiedFreshIDs = Set<UUID>()
            var indexSaved = false
            var cleanupErrors: [(URL, Error)] = []

            let lockedBody: () throws -> Void = {
                var extraRecordsByID: [UUID: PersistedFailedSaveRecord] = [:]
                var extraStrippedByID: [UUID: PersistedFailedSaveRecord] = [:]
                var obsoleteToRemoveAfterCommit: [URL] = Array(remainingObsolete.values)
                var supersededRetirementsByFilename: [String: (url: URL, record: RetiredFailedSaveRecord)] = [:]

                // H26-08, H28-03, H28-10: Verify existing spilled copy for duplicate failed saves before touching it;
                // reuse verified bytes in place, or repair to a new generation (writing a durable pending ownership
                // marker under the lock before indexing) and retire the broken copy ONLY after replacement bytes
                // AND index commit are both durable!
                if let dup = duplicateSpillVerifyRequest {
                    let existingValid = Self.verifySpillPayloadOnWorker(
                        at: dup.existingURL,
                        expectedByteSize: dup.expectedByteSize,
                        expectedDigest: dup.expectedDigest,
                        reader: customReader
                    )
                    if existingValid {
                        duplicateOutcome = (dup, dup.existingURL, false, true)
                    } else {
                        do {
                            // H33-06 & H-19: Persist and verify bounded intent marker BEFORE writing replacement payload.
                            try Self.writePendingMarkerLocked(
                                dup.replacementRecord,
                                strippedFallback: dup.strippedReplacementRecord,
                                in: spillDir,
                                markerWriter: customMarkerWriter
                            )
                            do {
                                try writer(Data(dup.incomingSnapshot.utf8), dup.replacementURL)
                            } catch {
                                try? FileManager.default.removeItem(
                                    at: Self.pendingMarkerURL(
                                        for: dup.replacementRecord.id,
                                        generation: dup.replacementRecord.effectiveStorageGeneration,
                                        in: spillDir
                                    )
                                )
                                throw error
                            }
                            extraRecordsByID[dup.entryID] = dup.replacementRecord
                            extraStrippedByID[dup.entryID] = dup.strippedReplacementRecord
                            var dupSuperseded: [(url: URL, record: RetiredFailedSaveRecord)] = []
                            if dup.existingURL.standardizedFileURL != dup.replacementURL.standardizedFileURL {
                                let rec = RetiredFailedSaveRecord(
                                    id: dup.entryID,
                                    storageGeneration: dup.existingStorageGeneration,
                                    spilledFilename: dup.existingURL.lastPathComponent
                                )
                                dupSuperseded.append((dup.existingURL, rec))
                                supersededRetirementsByFilename[rec.spilledFilename] = (dup.existingURL, rec)
                                obsoleteToRemoveAfterCommit.append(dup.existingURL)
                            }
                            newlyWrittenUnindexed[dup.entryID] = PendingUnindexedEntry(
                                record: dup.replacementRecord,
                                strippedRecord: dup.strippedReplacementRecord,
                                fileURL: dup.replacementURL,
                                snapshot: dup.incomingSnapshot,
                                supersededTargets: dupSuperseded
                            )
                            duplicateOutcome = (dup, dup.replacementURL, true, true)
                        } catch {
                            duplicateOutcome = (dup, nil, false, false)
                        }
                    }
                }

                for candidate in candidates {
                    let data = Data(candidate.snapshot.utf8)
                    do {
                        // H33-06 & H-19: Persist and verify bounded intent marker BEFORE writing spill payload.
                        try Self.writePendingMarkerLocked(
                            candidate.record,
                            strippedFallback: candidate.strippedRecord,
                            in: spillDir,
                            markerWriter: customMarkerWriter
                        )
                        do {
                            try writer(data, candidate.targetURL)
                        } catch {
                            try? FileManager.default.removeItem(
                                at: Self.pendingMarkerURL(
                                    for: candidate.record.id,
                                    generation: candidate.record.effectiveStorageGeneration,
                                    in: spillDir
                                )
                            )
                            throw error
                        }
                        payloadSucceededByEntryID[candidate.entryID] = true
                        extraRecordsByID[candidate.entryID] = candidate.record
                        extraStrippedByID[candidate.entryID] = candidate.strippedRecord
                        var candSuperseded: [(url: URL, record: RetiredFailedSaveRecord)] = []
                        if let oldURL = candidate.obsoleteURL,
                           oldURL.standardizedFileURL != candidate.targetURL.standardizedFileURL {
                            let oldGen = Self.parseStructuredFailedSaveFilename(oldURL.lastPathComponent)?.generation
                                ?? (candidate.record.effectiveStorageGeneration > 0 ? candidate.record.effectiveStorageGeneration - 1 : 0)
                            let rec = RetiredFailedSaveRecord(
                                id: candidate.entryID,
                                storageGeneration: oldGen,
                                spilledFilename: oldURL.lastPathComponent
                            )
                            candSuperseded.append((oldURL, rec))
                            supersededRetirementsByFilename[rec.spilledFilename] = (oldURL, rec)
                            obsoleteToRemoveAfterCommit.append(oldURL)
                        }
                        newlyWrittenUnindexed[candidate.entryID] = PendingUnindexedEntry(
                            record: candidate.record,
                            strippedRecord: candidate.strippedRecord,
                            fileURL: candidate.targetURL,
                            snapshot: candidate.snapshot,
                            supersededTargets: candSuperseded
                        )
                    } catch {
                        payloadSucceededByEntryID[candidate.entryID] = false
                    }
                }

                beforeIndexPublish?(indexURL)

                // R45 Host F-03: Verify every freshly written candidate and repaired duplicate
                // payload STILL exists with exact expected filename, length, and SHA-256 right
                // before publishing the index, so a vanished snapshot is never indexed as durable!
                for candidate in candidates where payloadSucceededByEntryID[candidate.entryID] == true {
                    let stillValid = Self.verifySpillPayloadOnWorker(
                        at: candidate.targetURL,
                        expectedByteSize: candidate.record.snapshotByteSize,
                        expectedDigest: candidate.record.snapshotDigestSHA256,
                        reader: customReader
                    )
                    if !stillValid {
                        payloadSucceededByEntryID[candidate.entryID] = false
                        extraRecordsByID.removeValue(forKey: candidate.entryID)
                        extraStrippedByID.removeValue(forKey: candidate.entryID)
                        newlyWrittenUnindexed.removeValue(forKey: candidate.entryID)
                        unverifiedFreshIDs.insert(candidate.entryID)
                        if let oldURL = candidate.obsoleteURL {
                            obsoleteToRemoveAfterCommit.removeAll { $0.standardizedFileURL == oldURL.standardizedFileURL }
                            supersededRetirementsByFilename.removeValue(forKey: oldURL.lastPathComponent)
                        }
                    }
                }
                if let dupOut = duplicateOutcome, dupOut.payloadSucceeded, let finalURL = dupOut.finalURL {
                    let dupStillValid = Self.verifySpillPayloadOnWorker(
                        at: finalURL,
                        expectedByteSize: dupOut.request.expectedByteSize,
                        expectedDigest: dupOut.request.expectedDigest,
                        reader: customReader
                    )
                    if !dupStillValid {
                        duplicateOutcome = (dupOut.request, nil, false, false)
                        extraRecordsByID.removeValue(forKey: dupOut.request.entryID)
                        extraStrippedByID.removeValue(forKey: dupOut.request.entryID)
                        newlyWrittenUnindexed.removeValue(forKey: dupOut.request.entryID)
                        unverifiedFreshIDs.insert(dupOut.request.entryID)
                        obsoleteToRemoveAfterCommit.removeAll { $0.standardizedFileURL == dupOut.request.existingURL.standardizedFileURL }
                        supersededRetirementsByFilename.removeValue(forKey: dupOut.request.existingURL.lastPathComponent)
                    }
                }

                func applyExtras(_ base: [PersistedFailedSaveRecord], extras: [UUID: PersistedFailedSaveRecord]) -> [PersistedFailedSaveRecord] {
                    var result: [PersistedFailedSaveRecord] = []
                    var seen = Set<UUID>()
                    for rec in base {
                        if let replacement = extras[rec.id] {
                            result.append(replacement)
                        } else {
                            result.append(rec)
                        }
                        seen.insert(rec.id)
                    }
                    for (id, rec) in extras where !seen.contains(id) {
                        result.append(rec)
                    }
                    return result
                }

                let pendingSnapshot: [UUID: PendingUnindexedEntry]
                let consentOverlays: [UUID: (includeFailureDiagnostics: Bool, metadataRevision: UInt64)]
                if let self {
                    self.spillCoordinatorLock.lock()
                    pendingSnapshot = self.pendingUnindexedRecordsByID
                    consentOverlays = self.latestConsentOverlayByID
                    self.spillCoordinatorLock.unlock()
                } else {
                    pendingSnapshot = [:]
                    consentOverlays = [:]
                }

                // H28-03: Verify every pending record's payload under the lock before merging it
                // into the index (recreating from retained snapshot if needed).
                var verifiedPendingList: [PersistedFailedSaveRecord] = []
                var verifiedStrippedPendingList: [PersistedFailedSaveRecord] = []
                var verifiedPendingByID: [UUID: PendingUnindexedEntry] = [:]
                var unverifiedIDs = Set<UUID>()
                for (pendingID, pendingVal) in pendingSnapshot where !removedIDs.contains(pendingID) && extraRecordsByID[pendingID] == nil {
                    var ok = Self.verifySpillPayloadOnWorker(
                        at: pendingVal.fileURL,
                        expectedByteSize: pendingVal.record.snapshotByteSize,
                        expectedDigest: pendingVal.record.snapshotDigestSHA256,
                        reader: customReader
                    )
                    if !ok, !pendingVal.snapshot.isEmpty {
                        let snapData = Data(pendingVal.snapshot.utf8)
                        if snapData.count == pendingVal.record.snapshotByteSize
                            && FeedbackAttachmentClient.digest(snapData) == pendingVal.record.snapshotDigestSHA256 {
                            if (try? Self.writePendingMarkerLocked(pendingVal.record, in: spillDir, markerWriter: customMarkerWriter)) != nil {
                                if (try? writer(snapData, pendingVal.fileURL)) != nil {
                                    ok = Self.verifySpillPayloadOnWorker(
                                        at: pendingVal.fileURL,
                                        expectedByteSize: pendingVal.record.snapshotByteSize,
                                        expectedDigest: pendingVal.record.snapshotDigestSHA256,
                                        reader: customReader
                                    )
                                } else {
                                    try? FileManager.default.removeItem(
                                        at: Self.pendingMarkerURL(
                                            for: pendingVal.record.id,
                                            generation: pendingVal.record.effectiveStorageGeneration,
                                            in: spillDir
                                        )
                                    )
                                }
                            }
                        }
                    }
                    if ok {
                        verifiedPendingList.append(pendingVal.record)
                        verifiedStrippedPendingList.append(pendingVal.strippedRecord)
                        verifiedPendingByID[pendingID] = pendingVal
                    } else {
                        unverifiedIDs.insert(pendingID)
                    }
                }
                unverifiedPendingIDs = Array(unverifiedIDs)

                for (_, pendingVal) in verifiedPendingByID {
                    for superseded in pendingVal.supersededTargets {
                        let name = superseded.record.spilledFilename
                        guard name != pendingVal.record.spilledFilename else { continue }
                        if let prev = supersededRetirementsByFilename[name] {
                            if superseded.record.storageGeneration > prev.record.storageGeneration {
                                supersededRetirementsByFilename[name] = superseded
                            }
                        } else {
                            supersededRetirementsByFilename[name] = superseded
                        }
                        if !obsoleteToRemoveAfterCommit.contains(where: { $0.standardizedFileURL == superseded.url.standardizedFileURL }) {
                            obsoleteToRemoveAfterCommit.append(superseded.url)
                        }
                    }
                }
                var allRetiredForBudgetByName: [String: RetiredFailedSaveRecord] = Dictionary(
                    retiredRecordsToPersist.map { ($0.spilledFilename, $0) },
                    uniquingKeysWith: { a, b in b.storageGeneration > a.storageGeneration ? b : a }
                )
                for (name, target) in supersededRetirementsByFilename {
                    if let prev = allRetiredForBudgetByName[name] {
                        if target.record.storageGeneration > prev.storageGeneration {
                            allRetiredForBudgetByName[name] = target.record
                        }
                    } else {
                        allRetiredForBudgetByName[name] = target.record
                    }
                }
                let effectiveBudgetRetiredRecords = Array(allRetiredForBudgetByName.values).sorted { $0.spilledFilename < $1.spilledFilename }

                var combinedLocal = applyExtras(existingLocalRecords.filter { !unverifiedIDs.contains($0.id) && !unverifiedFreshIDs.contains($0.id) }, extras: extraRecordsByID)
                var combinedStripped = applyExtras(existingStrippedLocalRecords.filter { !unverifiedIDs.contains($0.id) && !unverifiedFreshIDs.contains($0.id) }, extras: extraStrippedByID)
                let priorIndexData: Data? = {
                    if let customIndexReader {
                        return try? customIndexReader(indexURL)
                    }
                    guard FileManager.default.fileExists(atPath: indexURL.path) else { return nil }
                    return try? BoundedFileReader.read(indexURL, maxBytes: maxIndexBytes, rejectSymlink: true)
                }()
                let priorIndexExisted = priorIndexData != nil || FileManager.default.fileExists(atPath: indexURL.path)
                var committedEntries = try Self.mergeAndPublishIndexLocked(
                    localRecords: combinedLocal,
                    strippedLocalRecords: combinedStripped,
                    pendingUnindexedRecords: verifiedPendingList,
                    strippedPendingUnindexedRecords: verifiedStrippedPendingList,
                    latestConsentOverlays: consentOverlays,
                    retainedUnreadableRecords: retainedUnreadable,
                    explicitlyRemovedIDs: removedIDs,
                    additionalRetiredRecords: effectiveBudgetRetiredRecords,
                    spillDir: spillDir,
                    indexURL: indexURL,
                    maxIndexBytes: maxIndexBytes,
                    customIndexReader: customIndexReader,
                    customIndexWriter: customIndexWriter
                )
                indexSaved = true
                afterIndexPublishBeforeVerify?(indexURL)
                // R45 Host F-03 & R49 Host F-02: Re-verify committed ID, generation, filename,
                // length, and digest for every fresh candidate and duplicate repair AFTER index
                // publication. If any post-commit verification fails, roll back/republish the
                // index under the lock without the unverified entry so no stale record survives!
                var postCommitUnverifiedIDs = Set<UUID>()
                let committedByID = Dictionary(committedEntries.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                for candidate in candidates where payloadSucceededByEntryID[candidate.entryID] == true {
                    let expectedFilename = candidate.targetURL.lastPathComponent
                    guard let committed = committedByID[candidate.entryID],
                          committed.effectiveStorageGeneration == candidate.storageGeneration,
                          committed.spilledFilename == expectedFilename,
                          committed.snapshotByteSize == candidate.record.snapshotByteSize,
                          committed.snapshotDigestSHA256 == candidate.record.snapshotDigestSHA256,
                          Self.verifySpillPayloadOnWorker(
                            at: spillDir.appendingPathComponent(committed.spilledFilename),
                            expectedByteSize: committed.snapshotByteSize,
                            expectedDigest: committed.snapshotDigestSHA256,
                            reader: customReader
                          ) else {
                        payloadSucceededByEntryID[candidate.entryID] = false
                        unverifiedFreshIDs.insert(candidate.entryID)
                        postCommitUnverifiedIDs.insert(candidate.entryID)
                        if let oldURL = candidate.obsoleteURL {
                            obsoleteToRemoveAfterCommit.removeAll { $0.standardizedFileURL == oldURL.standardizedFileURL }
                            supersededRetirementsByFilename.removeValue(forKey: oldURL.lastPathComponent)
                        }
                        continue
                    }
                }
                if let dupOut = duplicateOutcome, dupOut.payloadSucceeded, let finalURL = dupOut.finalURL {
                    let expectedGen = dupOut.repaired
                        ? dupOut.request.replacementStorageGeneration
                        : dupOut.request.existingStorageGeneration
                    let expectedFilename = finalURL.lastPathComponent
                    let dupCommittedValid: Bool = {
                        guard let committed = committedByID[dupOut.request.entryID],
                              committed.effectiveStorageGeneration == expectedGen,
                              committed.spilledFilename == expectedFilename,
                              committed.snapshotByteSize == dupOut.request.expectedByteSize,
                              committed.snapshotDigestSHA256 == dupOut.request.expectedDigest,
                              Self.verifySpillPayloadOnWorker(
                                at: spillDir.appendingPathComponent(committed.spilledFilename),
                                expectedByteSize: committed.snapshotByteSize,
                                expectedDigest: committed.snapshotDigestSHA256,
                                reader: customReader
                              ) else {
                            return false
                        }
                        return true
                    }()
                    if !dupCommittedValid {
                        duplicateOutcome = (dupOut.request, nil, false, false)
                        unverifiedFreshIDs.insert(dupOut.request.entryID)
                        postCommitUnverifiedIDs.insert(dupOut.request.entryID)
                        obsoleteToRemoveAfterCommit.removeAll { $0.standardizedFileURL == dupOut.request.existingURL.standardizedFileURL }
                        supersededRetirementsByFilename.removeValue(forKey: dupOut.request.existingURL.lastPathComponent)
                    }
                }
                if !postCommitUnverifiedIDs.isEmpty {
                    for badID in postCommitUnverifiedIDs {
                        extraRecordsByID.removeValue(forKey: badID)
                        extraStrippedByID.removeValue(forKey: badID)
                        newlyWrittenUnindexed.removeValue(forKey: badID)
                    }
                    combinedLocal = applyExtras(
                        existingLocalRecords.filter { !unverifiedIDs.contains($0.id) && !unverifiedFreshIDs.contains($0.id) },
                        extras: extraRecordsByID
                    )
                    combinedStripped = applyExtras(
                        existingStrippedLocalRecords.filter { !unverifiedIDs.contains($0.id) && !unverifiedFreshIDs.contains($0.id) },
                        extras: extraStrippedByID
                    )
                    var rebuiltRetiredByName: [String: RetiredFailedSaveRecord] = Dictionary(
                        retiredRecordsToPersist.map { ($0.spilledFilename, $0) },
                        uniquingKeysWith: { a, b in b.storageGeneration > a.storageGeneration ? b : a }
                    )
                    for (name, target) in supersededRetirementsByFilename {
                        if let prev = rebuiltRetiredByName[name] {
                            if target.record.storageGeneration > prev.storageGeneration {
                                rebuiltRetiredByName[name] = target.record
                            }
                        } else {
                            rebuiltRetiredByName[name] = target.record
                        }
                    }
                    let cleanBudgetRetiredRecords = Array(rebuiltRetiredByName.values).sorted { $0.spilledFilename < $1.spilledFilename }
                    do {
                        let rollbackWriter: (Data, URL) throws -> Void = customIndexWriter ?? { data, dest in
                            try PrivateFileWriter.writeAtomic(data, to: dest)
                        }
                        if let priorIndexData {
                            try rollbackWriter(priorIndexData, indexURL)
                        } else if !priorIndexExisted {
                            if FileManager.default.fileExists(atPath: indexURL.path) {
                                try effectiveRemover(indexURL)
                            }
                        } else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        let hasOtherWorkToPublish = !combinedLocal.isEmpty
                            || !verifiedPendingList.isEmpty
                            || !removedIDs.isEmpty
                            || !cleanBudgetRetiredRecords.isEmpty
                            || !retainedUnreadable.isEmpty
                        if hasOtherWorkToPublish {
                            committedEntries = try Self.mergeAndPublishIndexLocked(
                                localRecords: combinedLocal,
                                strippedLocalRecords: combinedStripped,
                                pendingUnindexedRecords: verifiedPendingList,
                                strippedPendingUnindexedRecords: verifiedStrippedPendingList,
                                latestConsentOverlays: consentOverlays,
                                retainedUnreadableRecords: retainedUnreadable,
                                explicitlyRemovedIDs: removedIDs,
                                additionalRetiredRecords: cleanBudgetRetiredRecords,
                                spillDir: spillDir,
                                indexURL: indexURL,
                                maxIndexBytes: maxIndexBytes,
                                customIndexReader: customIndexReader,
                                customIndexWriter: customIndexWriter
                            )
                        } else {
                            committedEntries = []
                        }
                    } catch {
                        committedEntries = []
                        indexSaved = false
                    }
                }
                for rec in committedEntries where !unverifiedFreshIDs.contains(rec.id) && !unverifiedIDs.contains(rec.id) {
                    publishedMetadataRevByID[rec.id] = rec.effectiveMetadataRevision
                    Self.removePendingMarkersLocked(for: rec.id, upToGeneration: rec.effectiveStorageGeneration, in: spillDir)
                }
                for removedID in removedIDs {
                    Self.removePendingMarkersLocked(for: removedID, upToGeneration: nil, in: spillDir)
                }
                // H29-05: Verify committed pending payloads OUTSIDE `spillCoordinatorLock`, then
                // briefly reacquire ONLY to retire matching generations!
                var verifiedToRetire: [UUID: (url: URL, generation: UInt64)] = [:]
                for (pendingID, pendingVal) in pendingSnapshot where !removedIDs.contains(pendingID) {
                    if verifiedPendingByID[pendingID] != nil,
                       let committed = committedByID[pendingID],
                       committed.effectiveStorageGeneration >= pendingVal.record.effectiveStorageGeneration,
                       Self.verifySpillPayloadOnWorker(
                        at: spillDir.appendingPathComponent(committed.spilledFilename),
                        expectedByteSize: committed.snapshotByteSize,
                        expectedDigest: committed.snapshotDigestSHA256,
                        reader: customReader
                       ) {
                        verifiedToRetire[pendingID] = (
                            url: spillDir.appendingPathComponent(committed.spilledFilename),
                            generation: committed.effectiveStorageGeneration
                        )
                    }
                }
                if let self {
                    self.spillCoordinatorLock.lock()
                    for pendingID in pendingSnapshot.keys where removedIDs.contains(pendingID) {
                        self.pendingUnindexedRecordsByID.removeValue(forKey: pendingID)
                    }
                    for (pendingID, info) in verifiedToRetire {
                        if let currentPending = self.pendingUnindexedRecordsByID[pendingID],
                           currentPending.record.effectiveStorageGeneration <= info.generation {
                            self.pendingUnindexedRecordsByID.removeValue(forKey: pendingID)
                        }
                        committedPendingIDs.append(pendingID)
                        committedPendingByID[pendingID] = info
                    }
                    self.spillCoordinatorLock.unlock()
                }

                // H26-07, H26-08 & R42 Host F-03: Retire obsolete/superseded files ONLY AFTER
                // the merged index is durable, pruning tombstones ONLY for confirmed unlinks!
                var prunedSupersededAfterUnlink = Set<String>()
                for oldURL in obsoleteToRemoveAfterCommit {
                    do {
                        try effectiveRemover(oldURL)
                        if supersededRetirementsByFilename[oldURL.lastPathComponent] != nil {
                            prunedSupersededAfterUnlink.insert(oldURL.lastPathComponent)
                        }
                    } catch {
                        if Self.isNoSuchFileError(error) {
                            if supersededRetirementsByFilename[oldURL.lastPathComponent] != nil {
                                prunedSupersededAfterUnlink.insert(oldURL.lastPathComponent)
                            }
                        } else {
                            cleanupErrors.append((oldURL, error))
                        }
                    }
                }
                if !prunedSupersededAfterUnlink.isEmpty {
                    _ = try? Self.mergeAndPublishIndexLocked(
                        localRecords: combinedLocal,
                        strippedLocalRecords: combinedStripped,
                        pendingUnindexedRecords: verifiedPendingList,
                        strippedPendingUnindexedRecords: verifiedStrippedPendingList,
                        latestConsentOverlays: consentOverlays,
                        retainedUnreadableRecords: retainedUnreadable,
                        explicitlyRemovedIDs: removedIDs,
                        additionalRetiredRecords: effectiveBudgetRetiredRecords,
                        prunedRetiredFilenames: prunedSupersededAfterUnlink,
                        spillDir: spillDir,
                        indexURL: indexURL,
                        maxIndexBytes: maxIndexBytes,
                        customIndexReader: customIndexReader,
                        customIndexWriter: customIndexWriter
                    )
                }
            }

            do {
                try Self.withFailedSaveSpillLock(in: spillDir, enabled: useRealLock, timeout: lockTimeout) {
                    try lockedBody()
                }
            } catch {
                indexSaved = false
                // H27-05 & R42 Host F-03: Preserve any payload files AND their superseded older
                // generations that succeeded before the index write failed so ANY subsequent
                // metadata-only or budget index write promotes and retires them together!
                if let self, !newlyWrittenUnindexed.isEmpty {
                    self.spillCoordinatorLock.lock()
                    for (id, entry) in newlyWrittenUnindexed {
                        let existing = self.pendingUnindexedRecordsByID[id]
                        let existingGen = existing?.record.effectiveStorageGeneration ?? 0
                        if existing == nil || entry.record.effectiveStorageGeneration >= existingGen {
                            var combinedSupersededByName: [String: (url: URL, record: RetiredFailedSaveRecord)] = [:]
                            if let priorSuperseded = existing?.supersededTargets {
                                for s in priorSuperseded {
                                    combinedSupersededByName[s.record.spilledFilename] = s
                                }
                            }
                            for s in entry.supersededTargets {
                                if let prev = combinedSupersededByName[s.record.spilledFilename] {
                                    if s.record.storageGeneration > prev.record.storageGeneration {
                                        combinedSupersededByName[s.record.spilledFilename] = s
                                    }
                                } else {
                                    combinedSupersededByName[s.record.spilledFilename] = s
                                }
                            }
                            self.pendingUnindexedRecordsByID[id] = PendingUnindexedEntry(
                                record: entry.record,
                                strippedRecord: entry.strippedRecord,
                                fileURL: entry.fileURL,
                                snapshot: entry.snapshot,
                                supersededTargets: Array(combinedSupersededByName.values)
                            )
                        }
                    }
                    self.spillCoordinatorLock.unlock()
                }
            }

            var succeededEntryIDs: [UUID] = []
            var failedEntryIDs: [UUID] = []
            for candidate in candidates {
                let payloadOK = payloadSucceededByEntryID[candidate.entryID] ?? false
                if payloadOK && indexSaved {
                    succeededEntryIDs.append(candidate.entryID)
                } else {
                    failedEntryIDs.append(candidate.entryID)
                }
            }
            if let dupOut = duplicateOutcome {
                if dupOut.payloadSucceeded && indexSaved {
                    succeededEntryIDs.append(dupOut.request.entryID)
                } else {
                    failedEntryIDs.append(dupOut.request.entryID)
                }
            }
            if indexSaved {
                succeededEntryIDs.append(contentsOf: committedPendingIDs)
            }
            failedEntryIDs.append(contentsOf: unverifiedPendingIDs)
            let allSpillsOK = failedEntryIDs.isEmpty
            let effectiveIndexSaved = indexSaved && unverifiedPendingIDs.isEmpty && unverifiedFreshIDs.isEmpty
            let fullyDurable = allSpillsOK && effectiveIndexSaved

            Task { @MainActor [weak self] in
                guard let self else { completion?(); return }
                if indexSaved {
                    // H-07: Only clear `removedIDs` whose retirement tombstone was persisted in
                    // `retiredRecordsToPersist` or that had no spilled file on disk.
                    let persistedRetiredIDs = Set(retiredRecordsToPersist.map(\.id))
                    let stillPendingRetiredIDs = Set(self.pendingRetiredFailedSaveRecords.map(\.id)).subtracting(persistedRetiredIDs)
                    self.pendingExplicitlyRemovedFailedSaveIDs.subtract(removedIDs.subtracting(stillPendingRetiredIDs))
                    for (committedID, info) in committedPendingByID {
                        self.mutateFailedReportSave(committedID) { item in
                            if item.pendingUnindexedSpillURL != nil {
                                item.spilledSnapshotURL = info.url
                                item.committedSpillGeneration = max(item.committedSpillGeneration, info.generation)
                                item.pendingUnindexedSpillURL = nil
                                item.pendingUnindexedSpillGeneration = nil
                            }
                        }
                    }
                }
                if effectiveIndexSaved {
                    if self.statusKey == "Could not save recovery metadata for failed reports. Keep this window open and save a copy." {
                        self.setManagedStatusKey(nil)
                    }
                } else {
                    self.setManagedStatusKey("Could not save recovery metadata for failed reports. Keep this window open and save a copy.")
                }

                var needsPostCommitMetadataPublish = false

                if let dupOut = duplicateOutcome {
                    if let current = self.findFailedReportSave(dupOut.request.entryID),
                       current.spillAttemptToken == dupOut.request.attemptToken {
                        self.mutateFailedReportSave(dupOut.request.entryID) { item in
                            item.isSpillWriteInFlight = false
                            if let finalURL = dupOut.finalURL, dupOut.payloadSucceeded {
                                if indexSaved {
                                    let verifiedGen = dupOut.repaired
                                        ? dupOut.request.replacementStorageGeneration
                                        : dupOut.request.existingStorageGeneration
                                    item.spilledSnapshotURL = finalURL
                                    item.storageGeneration = verifiedGen
                                    item.committedSpillGeneration = verifiedGen
                                    item.hasUnrepairedBrokenSpill = false
                                    // R45 Host F-11: Once replacement (or verified existing) bytes match
                                    // the exact expected generation and SHA-256 in the committed index,
                                    // clear quarantine so normal Copy/Save actions resume immediately.
                                    if item.snapshotCorrupted {
                                        item.snapshotCorrupted = false
                                        item.lastRetryErrorKey = nil
                                    }
                                    item.pendingUnindexedSpillURL = nil
                                    item.pendingUnindexedSpillGeneration = nil
                                    if item.metadataRevision > (publishedMetadataRevByID[item.id] ?? 0) {
                                        needsPostCommitMetadataPublish = true
                                    }
                                } else if dupOut.repaired {
                                    // H28-10: Keep usable incoming snapshot AND generation-matched
                                    // pending URL when replacement write succeeded but index failed!
                                    item.storageGeneration = dupOut.request.replacementStorageGeneration
                                    item.hasUnrepairedBrokenSpill = false
                                    item.pendingUnindexedSpillURL = finalURL
                                    item.pendingUnindexedSpillGeneration = dupOut.request.replacementStorageGeneration
                                    if item.snapshot.isEmpty {
                                        item.snapshot = dupOut.request.incomingSnapshot
                                    }
                                } else {
                                    item.hasUnrepairedBrokenSpill = false
                                    if item.snapshot.isEmpty {
                                        item.snapshot = dupOut.request.incomingSnapshot
                                    }
                                }
                            } else {
                                // H28-10 & F-05: Replacement write failed for a broken committed spill file:
                                // retain the usable incoming snapshot and prevent RAM eviction until a
                                // subsequent spill/verification succeeds!
                                item.hasUnrepairedBrokenSpill = true
                                item.snapshot = dupOut.request.incomingSnapshot
                                item.lastRetryErrorKey = "Could not save recovery metadata for failed reports. Keep this window open and save a copy."
                            }
                        }
                    } else if dupOut.repaired, let finalURL = dupOut.finalURL {
                        self.scheduleRemoveSpillFile(at: finalURL, verifyUnreferencedInIndex: true)
                    }
                }
                for candidate in candidates {
                    let payloadOK = payloadSucceededByEntryID[candidate.entryID] ?? false
                    if let current = self.findFailedReportSave(candidate.entryID),
                       current.spillAttemptToken == candidate.attemptToken,
                       current.storageGeneration == candidate.storageGeneration {
                        self.mutateFailedReportSave(candidate.entryID) { item in
                            item.isSpillWriteInFlight = false
                            if payloadOK && indexSaved {
                                item.spilledSnapshotURL = candidate.targetURL
                                item.committedSpillGeneration = candidate.storageGeneration
                                item.hasUnrepairedBrokenSpill = false
                                item.pendingUnindexedSpillURL = nil
                                item.pendingUnindexedSpillGeneration = nil
                                if item.metadataRevision > (publishedMetadataRevByID[item.id] ?? 0) {
                                    needsPostCommitMetadataPublish = true
                                }
                            } else if payloadOK {
                                // H27-05: Keep RAM snapshot intact and remember the unindexed file
                                // until an index commit references it or the row is dismissed.
                                item.pendingUnindexedSpillURL = candidate.targetURL
                                item.pendingUnindexedSpillGeneration = candidate.storageGeneration
                            } else {
                                // R45 Host F-03 & R49 Host F-02: Payload disappeared or failed post-commit
                                // verification; keep the retryable in-memory snapshot non-evictable and
                                // surface the recovery metadata warning until a verified write succeeds.
                                item.hasUnrepairedBrokenSpill = true
                                item.lastRetryErrorKey = "Could not save recovery metadata for failed reports. Keep this window open and save a copy."
                                if item.snapshot.isEmpty {
                                    item.snapshot = candidate.snapshot
                                }
                            }
                        }
                    } else if payloadOK {
                        // H29-08: Verify under the index lock that `candidate.targetURL` is NOT
                        // still referenced in `failed-saves-index.json` before deleting it!
                        self.scheduleRemoveSpillFile(at: candidate.targetURL, verifyUnreferencedInIndex: true)
                    }
                }
                // R45 Host F-11: Recompute aggregate corrupted-snapshot warning immediately after repair.
                self.hasCorruptedFailedSaveWarning = self.allFailedReportSaves.contains { $0.snapshotCorrupted }
                self.trimFailedSaveInMemoryCacheToBudget()
                for (failedURL, err) in cleanupErrors {
                    self.recordFailedSpillCleanupFailure(url: failedURL, error: err)
                }
                if needsPostCommitMetadataPublish {
                    // H27-07: A consent toggle arrived after lockedBody snapshotted overlays and
                    // before MainActor applied the durable spill; hand the active recovery token
                    // directly to an immediate index republish so quit waits until consent is durable!
                    self.persistFailedSaveIndexAsync(
                        priorSpillSucceeded: allSpillsOK,
                        recoveryToken: effectiveRecoveryToken,
                        succeededEntryIDs: succeededEntryIDs,
                        failedEntryIDs: failedEntryIDs,
                        completion: completion
                    )
                    return
                }
                self.endRecoveryPersistenceToken(
                    effectiveRecoveryToken,
                    durable: fullyDurable,
                    indexGeneration: indexGeneration,
                    indexSaved: effectiveIndexSaved,
                    succeededEntryIDs: succeededEntryIDs,
                    failedEntryIDs: failedEntryIDs
                )
                completion?()
            }
        }
    }

    private func loadSnapshotPayloadAsync(
        for entry: FailedReportSave,
        allowCorruptedSalvage: Bool = false,
        completion: @escaping @MainActor (String?) -> Void
    ) {
        if !entry.snapshot.isEmpty {
            completion(entry.snapshot)
            return
        }
        // H28-10: Try a generation-matched pending replacement copy before falling back to
        // `spilledSnapshotURL`, applying identical length, SHA-256, and UTF-8 verification!
        var candidateURLs: [URL] = []
        if let pendingURL = entry.pendingUnindexedSpillURL,
           entry.pendingUnindexedSpillGeneration == entry.storageGeneration {
            candidateURLs.append(pendingURL)
        }
        if let spillURL = entry.spilledSnapshotURL,
           !candidateURLs.contains(where: { $0.standardizedFileURL == spillURL.standardizedFileURL }) {
            candidateURLs.append(spillURL)
        }
        guard !candidateURLs.isEmpty else {
            completion(nil)
            return
        }
        let expectedByteSize = entry.snapshotByteSize
        let expectedDigest = entry.snapshotDigestSHA256
        let reader = Self.failedSaveSpillReaderForTesting
        Self.failedSaveSpillIOQueue.async {
            let validatedLimit = Self.validatedFailedSaveReadLimit(for: expectedByteSize)
            let decoded: String? = {
                for candidateURL in candidateURLs {
                    guard let maxAllowedBytes = validatedLimit ?? (allowCorruptedSalvage ? (32 * 1024 * 1024) : nil) else {
                        continue
                    }
                    do {
                        // H23-18, H24-20 & R40 F-02: Read & verify >32 MiB self-written snapshots
                        // off-main with validated bounds so corrupt sizes never trap!
                        let data: Data
                        if let reader {
                            data = try reader(candidateURL)
                        } else {
                            data = try BoundedFileReader.read(candidateURL, maxBytes: maxAllowedBytes, rejectSymlink: true)
                        }
                        if validatedLimit != nil,
                           data.count == expectedByteSize,
                           FeedbackAttachmentClient.digest(data) == expectedDigest,
                           let text = String(data: data, encoding: .utf8) {
                            return text
                        }
                        // H-02: Only allow reading mismatched bytes when caller explicitly requests
                        // incomplete salvage of a quarantined damaged file!
                        if allowCorruptedSalvage, !data.isEmpty {
                            return String(decoding: data, as: UTF8.self)
                        }
                        continue
                    } catch {
                        continue
                    }
                }
                return nil
            }()
            Task { @MainActor in
                completion(decoded)
            }
        }
    }

    private func appendFailedReportSave(
        _ entry: FailedReportSave,
        recoveryToken: UUID? = nil,
        onSpillSettled: (() -> Void)? = nil
    ) {
        let effectiveRecoveryToken = recoveryToken ?? beginRecoveryPersistenceToken()
        let spillDir = Self.failedSaveSpillDirectory
        // H22-46 / H24-19 / H26-08: Deduplicate identical frozen snapshots per incident while
        // preserving stable ID, reusing a verified existing spill file in place (never deleting
        // the sole durable disk copy just because resident memory now fits the budget!), and
        // repairing a damaged/missing spill only AFTER replacement bytes AND index are durable!
        let matchesSamePayload: (FailedReportSave) -> Bool = { existing in
            existing.originIncidentID == entry.originIncidentID
                && existing.snapshotDigestSHA256 == entry.snapshotDigestSHA256
                && existing.isArchivedOldestDraft == entry.isArchivedOldestDraft
                && existing.needsMaterialReassembly == entry.needsMaterialReassembly
        }
        var duplicateVerifyReq: DuplicateSpillVerifyRequest? = nil
        if let existingIdx = failedReportSaves.firstIndex(where: matchesSamePayload) {
            // H33-17, R43 Host F-12 & R46 Host F-07: Deduplicate stored body while updating
            // filename, origin revisions, error, retry message, and incident draft atomically
            // ONLY when the incoming attempt is current or newer for this session.
            let preservedIncludeDiag = failedReportSaves[existingIdx].includeFailureDiagnostics
            if entry.originSaveRequestID >= failedReportSaves[existingIdx].originSaveRequestID {
                failedReportSaves[existingIdx].defaultFilename = entry.defaultFilename
                failedReportSaves[existingIdx].originNotesRevision = entry.originNotesRevision
                failedReportSaves[existingIdx].originDiagnosticsRevision = entry.originDiagnosticsRevision
                failedReportSaves[existingIdx].originDiagnosticsContentRevision = entry.originDiagnosticsContentRevision
                failedReportSaves[existingIdx].originSaveRequestID = entry.originSaveRequestID
                failedReportSaves[existingIdx].error = entry.error
                entry.failureDraft.includeDiagnostics = preservedIncludeDiag
                failedReportSaves[existingIdx].failureDraft = entry.failureDraft
                failedReportSaves[existingIdx].lastRetryErrorKey = entry.lastRetryErrorKey
            }
            failedReportSaves[existingIdx].materialReadFailed = failedReportSaves[existingIdx].materialReadFailed || entry.materialReadFailed
            failedReportSaves[existingIdx].metadataRevision &+= 1
            if let existingSpillURL = failedReportSaves[existingIdx].spilledSnapshotURL, !entry.snapshot.isEmpty {
                // H28-10 & F-05: Retain incoming snapshot against a distinct async attempt token
                // while keeping `storageGeneration` bound strictly to the actual backing file
                // (advancing to `replacementGen` only if verification fails and repair writes it)!
                failedReportSaves[existingIdx].snapshot = entry.snapshot
                failedReportSaves[existingIdx].spillAttemptToken &+= 1
                failedReportSaves[existingIdx].isSpillWriteInFlight = true
                let attemptToken = failedReportSaves[existingIdx].spillAttemptToken
                let existingGen = failedReportSaves[existingIdx].storageGeneration
                let replacementGen = existingGen &+ 1
                let replacementURL = spillDir.appendingPathComponent("failed-save-\(failedReportSaves[existingIdx].id.uuidString)-g\(replacementGen).md")
                let existingRow = failedReportSaves[existingIdx]
                duplicateVerifyReq = DuplicateSpillVerifyRequest(
                    entryID: existingRow.id,
                    attemptToken: attemptToken,
                    existingStorageGeneration: existingGen,
                    replacementStorageGeneration: replacementGen,
                    existingURL: existingSpillURL,
                    replacementURL: replacementURL,
                    incomingSnapshot: entry.snapshot,
                    expectedByteSize: existingRow.snapshotByteSize,
                    expectedDigest: existingRow.snapshotDigestSHA256,
                    isOverflow: false,
                    replacementRecord: makePersistedRecord(for: existingRow, spilledFilename: replacementURL.lastPathComponent, storageGenerationOverride: replacementGen, isOverflow: false, stripOversizedParentNotes: false, snapshotCorruptedOverride: false),
                    strippedReplacementRecord: makePersistedRecord(for: existingRow, spilledFilename: replacementURL.lastPathComponent, storageGenerationOverride: replacementGen, isOverflow: false, stripOversizedParentNotes: true, snapshotCorruptedOverride: false)
                )
            } else if failedReportSaves[existingIdx].isSpillWriteInFlight {
                // H29-08: Coalesce identical duplicate while generation `g` is already spilling
                // instead of bumping `storageGeneration` and letting g's callback delete the sole
                // indexed payload if g+1 subsequently fails!
                if !entry.snapshot.isEmpty && failedReportSaves[existingIdx].snapshot.isEmpty {
                    failedReportSaves[existingIdx].snapshot = entry.snapshot
                }
            } else if !entry.snapshot.isEmpty {
                failedReportSaves[existingIdx].snapshot = entry.snapshot
                failedReportSaves[existingIdx].storageGeneration &+= 1
                failedReportSaves[existingIdx].isSpillWriteInFlight = false
            }
            enforceFailedSaveMemoryBudgetAsync(
                duplicateSpillVerifyRequest: duplicateVerifyReq,
                recoveryToken: effectiveRecoveryToken,
                completion: onSpillSettled
            )
            return
        }
        if let overflowIdx = overflowFailedReportSaves.firstIndex(where: matchesSamePayload) {
            var existing = overflowFailedReportSaves.remove(at: overflowIdx)
            // H33-17, R43 Host F-12 & R46 Host F-07: Update promoted overflow duplicate metadata
            // atomically ONLY when the incoming request is current or newer for this session.
            let preservedIncludeDiag = existing.includeFailureDiagnostics
            if entry.originSaveRequestID >= existing.originSaveRequestID {
                existing.defaultFilename = entry.defaultFilename
                existing.originNotesRevision = entry.originNotesRevision
                existing.originDiagnosticsRevision = entry.originDiagnosticsRevision
                existing.originDiagnosticsContentRevision = entry.originDiagnosticsContentRevision
                existing.originSaveRequestID = entry.originSaveRequestID
                existing.error = entry.error
                entry.failureDraft.includeDiagnostics = preservedIncludeDiag
                existing.failureDraft = entry.failureDraft
                existing.lastRetryErrorKey = entry.lastRetryErrorKey
            }
            existing.materialReadFailed = existing.materialReadFailed || entry.materialReadFailed
            existing.metadataRevision &+= 1
            if let existingSpillURL = existing.spilledSnapshotURL, !entry.snapshot.isEmpty {
                // H28-10 & F-05: Keep `storageGeneration` bound to the actual backing file on overflow
                // duplicates as well, separating async attempt identity via `spillAttemptToken`!
                existing.snapshot = entry.snapshot
                existing.spillAttemptToken &+= 1
                existing.isSpillWriteInFlight = true
                let attemptToken = existing.spillAttemptToken
                let existingGen = existing.storageGeneration
                let replacementGen = existingGen &+ 1
                let replacementURL = spillDir.appendingPathComponent("failed-save-\(existing.id.uuidString)-g\(replacementGen).md")
                duplicateVerifyReq = DuplicateSpillVerifyRequest(
                    entryID: existing.id,
                    attemptToken: attemptToken,
                    existingStorageGeneration: existingGen,
                    replacementStorageGeneration: replacementGen,
                    existingURL: existingSpillURL,
                    replacementURL: replacementURL,
                    incomingSnapshot: entry.snapshot,
                    expectedByteSize: existing.snapshotByteSize,
                    expectedDigest: existing.snapshotDigestSHA256,
                    isOverflow: false,
                    replacementRecord: makePersistedRecord(for: existing, spilledFilename: replacementURL.lastPathComponent, storageGenerationOverride: replacementGen, isOverflow: false, stripOversizedParentNotes: false),
                    strippedReplacementRecord: makePersistedRecord(for: existing, spilledFilename: replacementURL.lastPathComponent, storageGenerationOverride: replacementGen, isOverflow: false, stripOversizedParentNotes: true)
                )
            } else if existing.isSpillWriteInFlight {
                // H29-08: Coalesce identical overflow duplicate while spill is already in flight.
                if !entry.snapshot.isEmpty && existing.snapshot.isEmpty {
                    existing.snapshot = entry.snapshot
                }
            } else if !entry.snapshot.isEmpty {
                existing.snapshot = entry.snapshot
                existing.storageGeneration &+= 1
                existing.isSpillWriteInFlight = false
            }
            failedReportSaves.append(existing)
        } else {
            failedReportSaves.append(entry)
        }
        // Never silently drop unrecovered snapshots above 8: move oldest excess into recoverable
        // overflow storage until explicitly saved or deliberately dismissed (H20-06).
        while failedReportSaves.count > 8 {
            overflowFailedReportSaves.append(failedReportSaves.removeFirst())
        }
        enforceFailedSaveMemoryBudgetAsync(
            duplicateSpillVerifyRequest: duplicateVerifyReq,
            recoveryToken: effectiveRecoveryToken,
            completion: onSpillSettled
        )
    }

    private func findFailedReportSave(_ id: UUID) -> FailedReportSave? {
        failedReportSaves.first(where: { $0.id == id })
            ?? overflowFailedReportSaves.first(where: { $0.id == id })
    }

    private func mutateFailedReportSave(_ id: UUID, bumpSyncRevision: Bool = true, _ body: (inout FailedReportSave) -> Void) {
        if let idx = failedReportSaves.firstIndex(where: { $0.id == id }) {
            body(&failedReportSaves[idx])
            if bumpSyncRevision { failedReportSaves[idx].rowSyncRevision &+= 1 }
        } else if let idx = overflowFailedReportSaves.firstIndex(where: { $0.id == id }) {
            body(&overflowFailedReportSaves[idx])
            if bumpSyncRevision { overflowFailedReportSaves[idx].rowSyncRevision &+= 1 }
        }
    }

    /// Updates a failed report row's diagnostics consent toggle, keeps its reporting draft aligned,
    /// and durably persists the choice in `failed-saves-index.json` under termination tracking
    /// whenever the row is disk-backed or spilling (H26-13, H27-06, H27-07).
    func setFailedReportSaveIncludeDiagnostics(
        _ id: UUID,
        _ include: Bool,
        completion: (() -> Void)? = nil
    ) {
        guard findFailedReportSave(id) != nil else {
            completion?()
            return
        }
        var shouldPersist = false
        var updatedMetaRev: UInt64 = 0
        mutateFailedReportSave(id) { item in
            item.includeFailureDiagnostics = include
            item.failureDraft.includeDiagnostics = include
            item.metadataRevision &+= 1
            updatedMetaRev = item.metadataRevision
            shouldPersist = (item.spilledSnapshotURL != nil || item.pendingUnindexedSpillURL != nil || item.isSpillWriteInFlight)
        }
        spillCoordinatorLock.lock()
        latestConsentOverlayByID[id] = (includeFailureDiagnostics: include, metadataRevision: updatedMetaRev)
        spillCoordinatorLock.unlock()
        if shouldPersist {
            let token = beginRecoveryPersistenceToken()
            persistFailedSaveIndexAsync(recoveryToken: token, completion: completion)
        } else {
            completion?()
        }
    }

    /// SwiftUI binding for a failed report row's "Include diagnostics" toggle that routes mutations
    /// through `setFailedReportSaveIncludeDiagnostics(_:_:)` for durable persistence (H26-13).
    func failedReportSaveDiagnosticsBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { self.findFailedReportSave(id)?.includeFailureDiagnostics ?? true },
            set: { self.setFailedReportSaveIncludeDiagnostics(id, $0) }
        )
    }

    private func removeFailedReportSaveAndBackfill(_ id: UUID, completion: (() -> Void)? = nil) {
        let existing = findFailedReportSave(id)
        // R40 F-06: Retire BOTH the indexed payload AND any pending unindexed replacement payload
        // with their actual generations so dismissing after a failed index publication never
        // leaves the replacement file alive to be resurrected by startup's unowned-file scan!
        var retiringTargetsByName: [String: (url: URL, record: RetiredFailedSaveRecord)] = [:]
        if let existing {
            if let indexedURL = existing.spilledSnapshotURL {
                let rec = RetiredFailedSaveRecord(
                    id: existing.id,
                    storageGeneration: existing.committedSpillGeneration,
                    spilledFilename: indexedURL.lastPathComponent
                )
                retiringTargetsByName[rec.spilledFilename] = (indexedURL, rec)
            }
            if let pendingURL = existing.pendingUnindexedSpillURL {
                let pendingGen = existing.pendingUnindexedSpillGeneration ?? existing.storageGeneration
                let rec = RetiredFailedSaveRecord(
                    id: existing.id,
                    storageGeneration: pendingGen,
                    spilledFilename: pendingURL.lastPathComponent
                )
                if let prev = retiringTargetsByName[rec.spilledFilename] {
                    if rec.storageGeneration > prev.record.storageGeneration {
                        retiringTargetsByName[rec.spilledFilename] = (pendingURL, rec)
                    }
                } else {
                    retiringTargetsByName[rec.spilledFilename] = (pendingURL, rec)
                }
            }
        }
        // R42 Host F-03: Also harvest any superseded earlier generations attached to an unindexed
        // pending replacement before clearing `pendingUnindexedRecordsByID[id]`.
        spillCoordinatorLock.lock()
        let removedPendingEntry = pendingUnindexedRecordsByID.removeValue(forKey: id)
        spillCoordinatorLock.unlock()
        if let removedPendingEntry {
            for superseded in removedPendingEntry.supersededTargets {
                let name = superseded.record.spilledFilename
                if let prev = retiringTargetsByName[name] {
                    if superseded.record.storageGeneration > prev.record.storageGeneration {
                        retiringTargetsByName[name] = superseded
                    }
                } else {
                    retiringTargetsByName[name] = superseded
                }
            }
        }
        let retiringTargets = Array(retiringTargetsByName.values)
            .sorted { $0.record.spilledFilename < $1.record.spilledFilename }
        for target in retiringTargets {
            if let idx = pendingRetiredFailedSaveRecords.firstIndex(where: { $0.spilledFilename == target.record.spilledFilename }) {
                if target.record.storageGeneration > pendingRetiredFailedSaveRecords[idx].storageGeneration {
                    pendingRetiredFailedSaveRecords[idx] = target.record
                }
            } else {
                pendingRetiredFailedSaveRecords.append(target.record)
            }
        }
        failedSaveMutationEpoch &+= 1
        removedFailedSaveEpochByID[id] = failedSaveMutationEpoch
        pendingExplicitlyRemovedFailedSaveIDs.insert(id)
        retainedUnreadablePersistedRecords.removeValue(forKey: id)
        spillCoordinatorLock.lock()
        latestConsentOverlayByID.removeValue(forKey: id)
        spillCoordinatorLock.unlock()
        markEntryResolvedInRecoveryTracker(id)
        failedReportSaves.removeAll { $0.id == id }
        overflowFailedReportSaves.removeAll { $0.id == id }
        while failedReportSaves.count < 8 && !overflowFailedReportSaves.isEmpty {
            failedReportSaves.insert(overflowFailedReportSaves.removeLast(), at: 0)
        }
        hasCorruptedFailedSaveWarning = allFailedReportSaves.contains { $0.snapshotCorrupted }
        let token = beginRecoveryPersistenceToken()
        let shouldRescanMaterials = existing?.needsMaterialReassembly == true
        persistFailedSaveIndexAsync(
            priorSpillSucceeded: true,
            retiringSpillTargetsAfterCommit: retiringTargets,
            recoveryToken: token,
            succeededEntryIDs: [id],
            completion: { [weak self] in
                guard let self, shouldRescanMaterials else {
                    completion?()
                    return
                }
                // H32-03: Removing a material-reassembling failed save frees its incident ID
                // from exclusion so any remaining saved spill materials surface immediately.
                self.reconcileRecoveredUnsentMaterialDraftsOnLaunch {
                    completion?()
                }
            }
        )
    }

    /// R43 Host F-14: Shared page size for overflowed failed report saves so the button count
    /// matches the exact number of rows revealed per click.
    static let olderFailedReportSavesPageSize = 8

    var nextOlderFailedReportSavesRevealCount: Int {
        min(overflowFailedReportSaves.count, Self.olderFailedReportSavesPageSize)
    }

    /// Surfaces at most `pageSize` (default 8) overflowed older failed report saves per activation
    /// so large failure queues stay paged and responsive (H20-06, H22-46, R43 Host F-14).
    func revealOlderFailedReportSaves(pageSize: Int = GeneralFeedbackDraftStore.olderFailedReportSavesPageSize) {
        guard !overflowFailedReportSaves.isEmpty else { return }
        let countToReveal = min(max(1, pageSize), overflowFailedReportSaves.count)
        let startIndex = overflowFailedReportSaves.count - countToReveal
        let batch = Array(overflowFailedReportSaves[startIndex...])
        overflowFailedReportSaves.removeSubrange(startIndex...)
        failedReportSaves.insert(contentsOf: batch, at: 0)
        let token = beginRecoveryPersistenceToken()
        persistFailedSaveIndexAsync(recoveryToken: token)
    }

    func dismissFailedReportSave(_ id: UUID, completion: (() -> Void)? = nil) {
        removeFailedReportSaveAndBackfill(id, completion: completion)
    }

    /// Copies the exact frozen snapshot of a failed save attempt rather than the currently active
    /// draft; reads spilled payloads off-main on `failedSaveSpillIOQueue` and versions copy intents
    /// + storage generations so dismissing/refreshing the row or starting a newer copy cancels a
    /// late clipboard write cleanly (H18-14, H19-04, H20-05, H22-40, H22-46, H24-20).
    /// When `reportOnly` is true (offered after a persistent material read error, H33-03), copies
    /// ONLY the intact base report without re-reading unreadable materials, explains the omission,
    /// and preserves the row for full recovery later.
    @discardableResult
    func copyFailedReportSnapshot(
        _ id: UUID,
        allowChangedMaterials: Bool = false,
        reportOnly: Bool = false,
        allowCorruptedSalvage: Bool = false,
        using writer: @escaping (String) -> Bool = { text in
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(text, forType: .string)
        },
        completion: ((Bool) -> Void)? = nil
    ) -> Bool {
        guard let entry = findFailedReportSave(id) else {
            completion?(false)
            return false
        }
        latestCopyRequestID &+= 1
        let capturedCopyReqID = latestCopyRequestID
        let capturedGen = entry.storageGeneration
        let clearStaleCopyError: () -> Void = { [weak self] in
            self?.mutateFailedReportSave(id) { item in
                if item.lastRetryErrorKey == Self.failedCopyRetryErrorKey {
                    item.lastRetryErrorKey = nil
                }
            }
        }
        if entry.snapshotCorrupted && !allowCorruptedSalvage {
            mutateFailedReportSave(id) { item in
                item.lastRetryErrorKey = Self.corruptedSnapshotWarningKey
            }
            completion?(false)
            return false
        }
        // Fast path when payload is already in RAM and needs no async material reassembly.
        if !entry.snapshot.isEmpty && !entry.snapshotCorrupted && (!entry.needsMaterialReassembly || reportOnly) {
            if writer(entry.snapshot) {
                if reportOnly && entry.needsMaterialReassembly {
                    let msgKey = "Copied the report text without reproduction materials. The unresolved draft was kept so you can retry full recovery later."
                    mutateFailedReportSave(id) { item in
                        item.lastRetryErrorKey = msgKey
                    }
                    setManagedStatusKey(msgKey)
                } else {
                    clearStaleCopyError()
                    if trackingIncident.id == entry.originIncidentID && !entry.isArchivedOldestDraft {
                        setManagedStatusKey("Report copied.")
                    }
                }
                completion?(true)
                return true
            } else {
                mutateFailedReportSave(id) { item in
                    item.lastRetryErrorKey = Self.failedCopyRetryErrorKey
                }
                completion?(false)
                return false
            }
        }
        loadSnapshotPayloadAsync(for: entry, allowCorruptedSalvage: allowCorruptedSalvage && entry.snapshotCorrupted) { [weak self] baseBody in
            guard let self else { completion?(false); return }
            guard self.latestCopyRequestID == capturedCopyReqID,
                  let liveEntry = self.findFailedReportSave(id),
                  liveEntry.storageGeneration == capturedGen else {
                completion?(false)
                return
            }
            if liveEntry.snapshotCorrupted && !allowCorruptedSalvage {
                self.mutateFailedReportSave(id) { item in
                    item.lastRetryErrorKey = Self.corruptedSnapshotWarningKey
                }
                completion?(false)
                return
            }
            guard let baseBody else {
                // H23-18: Never give circular "save it instead" advice when local spill reading itself failed.
                self.mutateFailedReportSave(id) { item in
                    item.lastRetryErrorKey = liveEntry.snapshotCorrupted
                        ? Self.corruptedSnapshotWarningKey
                        : "Could not read the saved report snapshot from local storage."
                }
                completion?(false)
                return
            }
            if liveEntry.snapshotCorrupted && allowCorruptedSalvage {
                if writer(baseBody) {
                    self.mutateFailedReportSave(id) { item in
                        item.lastRetryErrorKey = Self.corruptedSnapshotWarningKey
                    }
                    completion?(true)
                } else {
                    self.mutateFailedReportSave(id) { item in
                        item.lastRetryErrorKey = Self.failedCopyRetryErrorKey
                    }
                    completion?(false)
                }
                return
            }
            if liveEntry.needsMaterialReassembly && reportOnly {
                if writer(baseBody) {
                    let msgKey = "Copied the report text without reproduction materials. The unresolved draft was kept so you can retry full recovery later."
                    self.mutateFailedReportSave(id) { item in
                        item.lastRetryErrorKey = msgKey
                    }
                    self.setManagedStatusKey(msgKey)
                    completion?(true)
                } else {
                    self.mutateFailedReportSave(id) { item in
                        item.lastRetryErrorKey = Self.failedCopyRetryErrorKey
                    }
                    completion?(false)
                }
                return
            }
            if liveEntry.needsMaterialReassembly {
                let originID = liveEntry.originIncidentID
                // H29-11 & H30-02: When copying "Current Version":
                // - If the original parent draft still exists, assemble parent AND materials from ONE
                //   coherent revision and re-verify before output (requiring re-confirmation if disk
                //   materials changed again between warning and approval).
                // - If the original parent draft is gone (e.g. after relaunch), first activation
                //   explicitly identifies that only the frozen report snapshot remains; second
                //   activation exports ONLY the stored frozen `baseBody` directly without reading
                //   or appending later-modified disk materials!
                let capturedLiveParent: (baseBody: String, notes: String, includeDiagnostics: Bool, diagnostics: String, notesRev: UInt64, diagRev: UInt64, diagContentRev: UInt64)?
                if allowChangedMaterials {
                    let expectedCopyConsent = FailedReportSave.FrozenReportExportConsent(
                        action: .copy,
                        storageGeneration: capturedGen,
                        snapshotDigestSHA256: liveEntry.snapshotDigestSHA256
                    )
                    if let currentParent = self.liveParentReportSnapshot(for: originID) {
                        capturedLiveParent = currentParent
                    } else if liveEntry.frozenReportExportConsent != expectedCopyConsent {
                        self.mutateFailedReportSave(id) { item in
                            item.frozenReportExportConsent = expectedCopyConsent
                            item.lastRetryErrorKey = "The original draft is no longer available. Only the frozen report snapshot remains; select the action again to copy that frozen snapshot."
                        }
                        completion?(false)
                        return
                    } else {
                        // H30-02: Export the stored frozen snapshot bytes directly — never read or
                        // append post-failure disk materials that were outside the promised snapshot.
                        if writer(baseBody) {
                            clearStaleCopyError()
                            if self.trackingIncident.id == originID {
                                self.setManagedStatusKey("Report copied.")
                            }
                            completion?(true)
                        } else {
                            self.mutateFailedReportSave(id) { item in
                                item.lastRetryErrorKey = Self.failedCopyRetryErrorKey
                            }
                            completion?(false)
                        }
                        return
                    }
                } else {
                    capturedLiveParent = nil
                }
                FeedbackMaterialWindow.readMaterialExportSupplementAsync(
                    for: originID,
                    parentNotes: capturedLiveParent?.notes ?? liveEntry.parentNotesAtFailure,
                    parentNotesEditRevision: capturedLiveParent?.notesRev ?? liveEntry.originNotesRevision,
                    parentIncludeDiagnostics: capturedLiveParent?.includeDiagnostics ?? liveEntry.parentIncludeDiagnosticsAtFailure,
                    parentDiagnostics: capturedLiveParent?.diagnostics,
                    forceDiskScan: true
                ) { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self else { completion?(false); return }
                        // H22-40 / H24-20: Check entry still exists, generation matches, AND this
                        // copy intent is still the latest immediately before touching the clipboard!
                        guard self.latestCopyRequestID == capturedCopyReqID,
                              let currentEntry = self.findFailedReportSave(id),
                              currentEntry.storageGeneration == capturedGen else {
                            completion?(false)
                            return
                        }
                        if let expectedParent = capturedLiveParent {
                            guard let latestParent = self.liveParentReportSnapshot(for: originID),
                                  latestParent.notesRev == expectedParent.notesRev,
                                  latestParent.diagRev == expectedParent.diagRev,
                                  latestParent.diagContentRev == expectedParent.diagContentRev else {
                                self.mutateFailedReportSave(id) { item in
                                    item.lastRetryErrorKey = "The draft changed while preparing the current version. Try again to copy the latest text."
                                }
                                completion?(false)
                                return
                            }
                        }
                        switch result {
                        case .success(let supplement):
                            self.mutateFailedReportSave(id) { item in
                                item.materialReadFailed = false
                            }
                            // H33-04: Verify live material edit revision on MainActor before copying
                            // so edits made while the forced disk scan was outstanding cannot export
                            // an obsolete snapshot as current!
                            let materialEditedDuringScan =
                                FeedbackMaterialWindow.currentMaterialEditRevision(for: originID)
                                != supplement.capturedMaterialEditRevision
                            // H26-14: When no verified persistent digest was captured at failure time,
                            // treat the baseline as unverifiable and require explicit review before
                            // combining later-read disk text with the frozen report.
                            let baselineUnverifiable = currentEntry.unverifiableMaterialBaseline
                                || currentEntry.expectedPersistentMaterialVersionDigest == nil
                            let revisionChanged: Bool
                            if let expectedPersistent = currentEntry.expectedPersistentMaterialVersionDigest {
                                revisionChanged = materialEditedDuringScan
                                    || supplement.persistentMaterialVersionDigest != expectedPersistent
                            } else {
                                revisionChanged = materialEditedDuringScan
                                    || baselineUnverifiable
                                    || (currentEntry.expectedMaterialEditRevision != nil
                                        && supplement.capturedMaterialEditRevision != currentEntry.expectedMaterialEditRevision)
                            }
                            let materialsAbsent = (supplement.markdown == nil)
                            if (revisionChanged || materialsAbsent) && !allowChangedMaterials {
                                self.mutateFailedReportSave(id) { item in
                                    item.materialsDriftDetected = true
                                    item.lastReviewedMaterialVersionDigest = supplement.persistentMaterialVersionDigest
                                    item.lastRetryErrorKey = "Reproduction materials changed or are unavailable since this failed save. Review the current draft before copying or saving."
                                }
                                if currentEntry.spilledSnapshotURL != nil {
                                    let token = self.beginRecoveryPersistenceToken()
                                    self.persistFailedSaveIndexAsync(recoveryToken: token)
                                }
                                completion?(false)
                                return
                            }
                            if allowChangedMaterials && materialEditedDuringScan {
                                self.mutateFailedReportSave(id) { item in
                                    item.lastRetryErrorKey = "The draft changed while preparing the current version. Try again to copy the latest text."
                                }
                                completion?(false)
                                return
                            }
                            // H30-02: When approving changed materials for a live parent, bind approval
                            // to the exact material version seen at the warning; if materials changed
                            // again between warning and click, update the observed version and require
                            // renewed confirmation before exporting.
                            if allowChangedMaterials,
                               let reviewedDigest = currentEntry.lastReviewedMaterialVersionDigest,
                               reviewedDigest != supplement.persistentMaterialVersionDigest {
                                self.mutateFailedReportSave(id) { item in
                                    item.lastReviewedMaterialVersionDigest = supplement.persistentMaterialVersionDigest
                                    item.lastRetryErrorKey = "The draft changed while preparing the current version. Try again to copy the latest text."
                                }
                                completion?(false)
                                return
                            }
                            let effectiveBase = capturedLiveParent?.baseBody ?? baseBody
                            let combined = effectiveBase + (supplement.markdown ?? "")
                            if writer(combined) {
                                clearStaleCopyError()
                                if self.trackingIncident.id == originID {
                                    self.setManagedStatusKey("Report copied.")
                                }
                                completion?(true)
                            } else {
                                self.mutateFailedReportSave(id) { item in
                                    item.lastRetryErrorKey = Self.failedCopyRetryErrorKey
                                }
                                completion?(false)
                            }
                        case .failure:
                            self.mutateFailedReportSave(id) { item in
                                item.materialReadFailed = true
                                item.lastRetryErrorKey = "Could not read reproduction materials for the oldest draft. You can still copy or save the report text alone, or try full recovery again."
                            }
                            if currentEntry.spilledSnapshotURL != nil {
                                let token = self.beginRecoveryPersistenceToken()
                                self.persistFailedSaveIndexAsync(recoveryToken: token)
                            }
                            completion?(false)
                        }
                    }
                }
                return
            }
            if writer(baseBody) {
                clearStaleCopyError()
                if self.trackingIncident.id == liveEntry.originIncidentID && !liveEntry.isArchivedOldestDraft {
                    self.setManagedStatusKey("Report copied.")
                }
                completion?(true)
            } else {
                self.mutateFailedReportSave(id) { item in
                    item.lastRetryErrorKey = Self.failedCopyRetryErrorKey
                }
                completion?(false)
            }
        }
        return true
    }

    /// Retries writing a failed save's exact frozen snapshot (reading spilled payloads off-main so
    /// `@MainActor` stays responsive, reconciling by entry ID, storage generation, and request ID)
    /// to a new destination. Rejects silent substitution if materials changed or disappeared until
    /// explicitly confirmed (H18-14, H19-04, H19-12, H20-05, H24-20).
    /// When `reportOnly` is true (H33-03), saves ONLY the intact base report text without reading
    /// unreadable materials, explains the omission, and keeps the unresolved row for full recovery.
    func retrySaveFailedReportSnapshot(
        _ id: UUID,
        to url: URL,
        allowChangedMaterials: Bool = false,
        reportOnly: Bool = false,
        allowCorruptedSalvage: Bool = false,
        writer: ((String, URL) throws -> Void)? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard let entry = findFailedReportSave(id) else {
            completion?(false)
            return
        }
        let capturedGen = entry.storageGeneration
        latestFailedSaveRetryReqByID[id, default: 0] &+= 1
        let capturedRetryReq = latestFailedSaveRetryReqByID[id]!
        beginFailedSaveRetryTracking(for: id)
        let finishRetry: (Bool) -> Void = { [weak self] ok in
            self?.endFailedSaveRetryTracking(for: id)
            completion?(ok)
        }
        let beforeHook = Self.beforeReportWriteHookForTesting
        let replaceConfirmProvider = replaceConfirmationProviderForTesting
        // Capture destination expectation AT confirmation so independent files created or changed
        // before queued write execution are never overwritten silently (H25-04, H28-04).
        enum PostSuccessRowDisposition {
            case retireRow
            case preserveWithoutMaterials
            case preserveCorruptedSalvage
        }
        let ticket = DestinationPublicationQueue.shared.reserveTicket(for: url)
        let performWrite: (FailedReportSave, String, PostSuccessRowDisposition) -> Void = { [weak self] liveEntry, finalSnapshot, postSuccessDisposition in
            let finalBytes = Data(finalSnapshot.utf8)
            DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: url) { [weak self] isSuperseded, expectation, selfPubRev, releaseQueue in
                if isSuperseded() {
                    releaseQueue(.superseded, nil)
                    Task { @MainActor in finishRetry(false) }
                    return
                }
                let resolvedExp: DestinationExpectation
                if writer == nil {
                    switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                        targetURL: url,
                        expectation: expectation,
                        selfPublishedRevision: selfPubRev,
                        hostWindow: nil,
                        confirmationProvider: replaceConfirmProvider
                    ) {
                    case .success(let exp):
                        resolvedExp = exp
                    case .failure(let resolveError):
                        if (resolveError as? CocoaError)?.code == .userCancelled {
                            releaseQueue(.cancelled, nil)
                            Task { @MainActor in finishRetry(false) }
                            return
                        }
                        releaseQueue(.failed, nil)
                        Task { @MainActor [weak self] in
                            guard let self else { finishRetry(false); return }
                            if self.latestFailedSaveRetryReqByID[id] == capturedRetryReq {
                                self.mutateFailedReportSave(id) { item in
                                    item.lastRetryErrorKey = "Could not save the report. You can copy it instead."
                                }
                            }
                            finishRetry(false)
                        }
                        return
                    }
                    if isSuperseded() {
                        releaseQueue(.superseded, nil)
                        Task { @MainActor in finishRetry(false) }
                        return
                    }
                } else {
                    resolvedExp = expectation
                }
                let writeResult: Result<BoundedFileReader.FileRevisionSnapshot?, Error>
                if resolvedExp == .captureTimedOut {
                    writeResult = .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
                } else if let writer {
                    writeResult = Result {
                        try writer(finalSnapshot, url)
                        return PrivateFileWriter.lstatRevision(at: url)
                    }
                } else {
                    beforeHook?(url)
                    writeResult = Result {
                        try PrivateFileWriter.writeAtomicWithExpectation(
                            finalBytes,
                            to: url,
                            expectation: resolvedExp,
                            selfPublishedRevision: selfPubRev
                        )
                    }
                }
                let ok: Bool
                let writeError: Error?
                let savedRev: BoundedFileReader.FileRevisionSnapshot?
                switch writeResult {
                case .success(let rev):
                    if writer == nil {
                        if let verifiedRev = Self.verifyPublishedReportRevision(at: url, expectedBytes: finalBytes, returnedRevision: rev) {
                            ok = true
                            writeError = nil
                            savedRev = verifiedRev
                        } else {
                            ok = false
                            writeError = DestinationPublicationError.destinationChanged
                            savedRev = nil
                        }
                    } else {
                        ok = true
                        writeError = nil
                        savedRev = rev
                    }
                case .failure(let err):
                    ok = false
                    writeError = err
                    savedRev = nil
                }
                releaseQueue(ok ? .succeeded : .failed, savedRev)
                Task { @MainActor [weak self] in
                    guard let self else { finishRetry(false); return }
                    if !ok {
                        self.recordPreservedConflictIfNeeded(
                            from: writeError,
                            defaultFilename: url.lastPathComponent.isEmpty ? liveEntry.defaultFilename : url.lastPathComponent
                        )
                    }
                    // H34-03: Only the latest retry request for `id` may retire the recovery row
                    // or update its status; an earlier slow write to A must never remove the row
                    // and silently cancel a newer confirmed Save Elsewhere to B.
                    let isLatestRetry = (self.latestFailedSaveRetryReqByID[id] == capturedRetryReq)
                    let matchesActiveDraft = (
                        !liveEntry.isArchivedOldestDraft
                            && self.trackingIncident.id == liveEntry.originIncidentID
                            && self.notesEditRevision == liveEntry.originNotesRevision
                            && self.diagnosticsEditRevision == liveEntry.originDiagnosticsRevision
                            && self.diagnosticsContentRevision == liveEntry.originDiagnosticsContentRevision
                            && self.latestSaveRequestID == liveEntry.originSaveRequestID
                    )
                    if isLatestRetry {
                        if ok {
                            switch postSuccessDisposition {
                            case .preserveCorruptedSalvage:
                                // F-15: Preserve the damaged-source warning on the row and report
                                // an incomplete-copy salvage rather than claiming missing materials!
                                self.mutateFailedReportSave(id) { item in
                                    item.lastRetryErrorKey = Self.corruptedSnapshotWarningKey
                                }
                                self.setManagedStatusKey("Saved an incomplete copy of the damaged report. The damaged snapshot was kept for reference.")
                            case .preserveWithoutMaterials:
                                let msgKey = "Saved the report text without reproduction materials. The unresolved draft was kept so you can retry full recovery later."
                                self.mutateFailedReportSave(id) { item in
                                    item.lastRetryErrorKey = msgKey
                                }
                                self.setManagedStatusKey(msgKey)
                            case .retireRow:
                                self.removeFailedReportSaveAndBackfill(id)
                                if matchesActiveDraft {
                                    self.setManagedStatusKey("Report saved.")
                                }
                            }
                        } else {
                            self.mutateFailedReportSave(id) { item in
                                item.lastRetryErrorKey = "Could not save the report. You can copy it instead."
                            }
                            if matchesActiveDraft {
                                self.setManagedStatusKey("Could not save the report. You can copy it instead.")
                            }
                        }
                    }
                    finishRetry(ok)
                }
            }
        }
        loadSnapshotPayloadAsync(for: entry, allowCorruptedSalvage: allowCorruptedSalvage && entry.snapshotCorrupted) { [weak self] baseSnapshot in
            guard let self else {
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                finishRetry(false)
                return
            }
            guard self.latestFailedSaveRetryReqByID[id] == capturedRetryReq,
                  let liveEntry = self.findFailedReportSave(id),
                  liveEntry.storageGeneration == capturedGen else {
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                finishRetry(false)
                return
            }
            if liveEntry.snapshotCorrupted && !allowCorruptedSalvage {
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                self.mutateFailedReportSave(id) { item in
                    item.lastRetryErrorKey = Self.corruptedSnapshotWarningKey
                }
                finishRetry(false)
                return
            }
            guard let baseSnapshot else {
                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .failed)
                // H23-18: Never give circular "copy it instead" advice when local spill reading itself failed.
                self.mutateFailedReportSave(id) { item in
                    item.lastRetryErrorKey = liveEntry.snapshotCorrupted
                        ? Self.corruptedSnapshotWarningKey
                        : "Could not read the saved report snapshot from local storage."
                }
                finishRetry(false)
                return
            }
            if liveEntry.snapshotCorrupted && allowCorruptedSalvage {
                performWrite(liveEntry, baseSnapshot, .preserveCorruptedSalvage)
                return
            }
            if liveEntry.needsMaterialReassembly && reportOnly {
                performWrite(liveEntry, baseSnapshot, .preserveWithoutMaterials)
                return
            }
            if liveEntry.needsMaterialReassembly {
                let originID = liveEntry.originIncidentID
                // H29-11, H30-02 & H-03: Build "Save Current Version" parent AND supplement from ONE
                // coherent revision of the live/archived draft; if the original parent draft is
                // gone, bind frozen-text consent strictly to `.save` + storageGeneration + digest,
                // warn that ONLY frozen text without materials will be saved, and preserve the
                // unresolved row after a frozen text-only save (`preserveRowAfterSuccess: true`).
                let capturedLiveParent: (baseBody: String, notes: String, includeDiagnostics: Bool, diagnostics: String, notesRev: UInt64, diagRev: UInt64, diagContentRev: UInt64)?
                if allowChangedMaterials {
                    let expectedSaveConsent = FailedReportSave.FrozenReportExportConsent(
                        action: .save,
                        storageGeneration: capturedGen,
                        snapshotDigestSHA256: liveEntry.snapshotDigestSHA256
                    )
                    if let currentParent = self.liveParentReportSnapshot(for: originID) {
                        capturedLiveParent = currentParent
                    } else if liveEntry.frozenReportExportConsent != expectedSaveConsent {
                        DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                        self.mutateFailedReportSave(id) { item in
                            item.frozenReportExportConsent = expectedSaveConsent
                            item.lastRetryErrorKey = "The original draft is no longer available. Select Save Frozen Text Only again to save only the frozen report text without reproduction materials; this entry will stay open for recovery."
                        }
                        finishRetry(false)
                        return
                    } else {
                        // H30-02 & H-03: Save ONLY the stored frozen snapshot bytes directly AND
                        // preserve the unresolved row because reproduction materials were omitted!
                        performWrite(liveEntry, baseSnapshot, .preserveWithoutMaterials)
                        return
                    }
                } else {
                    capturedLiveParent = nil
                }
                FeedbackMaterialWindow.readMaterialExportSupplementAsync(
                    for: originID,
                    parentNotes: capturedLiveParent?.notes ?? liveEntry.parentNotesAtFailure,
                    parentNotesEditRevision: capturedLiveParent?.notesRev ?? liveEntry.originNotesRevision,
                    parentIncludeDiagnostics: capturedLiveParent?.includeDiagnostics ?? liveEntry.parentIncludeDiagnosticsAtFailure,
                    parentDiagnostics: capturedLiveParent?.diagnostics,
                    forceDiskScan: true
                ) { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self else {
                            DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                            finishRetry(false)
                            return
                        }
                        guard self.latestFailedSaveRetryReqByID[id] == capturedRetryReq,
                              let currentEntry = self.findFailedReportSave(id),
                              currentEntry.storageGeneration == capturedGen else {
                            DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                            finishRetry(false)
                            return
                        }
                        if let expectedParent = capturedLiveParent {
                            guard let latestParent = self.liveParentReportSnapshot(for: originID),
                                  latestParent.notesRev == expectedParent.notesRev,
                                  latestParent.diagRev == expectedParent.diagRev,
                                  latestParent.diagContentRev == expectedParent.diagContentRev else {
                                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                                self.mutateFailedReportSave(id) { item in
                                    item.lastRetryErrorKey = "The draft changed while preparing the current version. Try again to save the latest text."
                                }
                                finishRetry(false)
                                return
                            }
                        }
                        switch result {
                        case .success(let supplement):
                            self.mutateFailedReportSave(id) { item in
                                item.materialReadFailed = false
                            }
                            // H33-04: Compare captured revision against live material edit revision
                            // on MainActor before handing off the write!
                            let materialEditedDuringScan =
                                FeedbackMaterialWindow.currentMaterialEditRevision(for: originID)
                                != supplement.capturedMaterialEditRevision
                            let baselineUnverifiable = currentEntry.unverifiableMaterialBaseline
                                || currentEntry.expectedPersistentMaterialVersionDigest == nil
                            let revisionChanged: Bool
                            if let expectedPersistent = currentEntry.expectedPersistentMaterialVersionDigest {
                                revisionChanged = materialEditedDuringScan
                                    || supplement.persistentMaterialVersionDigest != expectedPersistent
                            } else {
                                revisionChanged = materialEditedDuringScan
                                    || baselineUnverifiable
                                    || (currentEntry.expectedMaterialEditRevision != nil
                                        && supplement.capturedMaterialEditRevision != currentEntry.expectedMaterialEditRevision)
                            }
                            let materialsAbsent = (supplement.markdown == nil)
                            if (revisionChanged || materialsAbsent) && !allowChangedMaterials {
                                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                                self.mutateFailedReportSave(id) { item in
                                    item.materialsDriftDetected = true
                                    item.lastReviewedMaterialVersionDigest = supplement.persistentMaterialVersionDigest
                                    item.lastRetryErrorKey = "Reproduction materials changed or are unavailable since this failed save. Review the current draft before copying or saving."
                                }
                                if currentEntry.spilledSnapshotURL != nil {
                                    let token = self.beginRecoveryPersistenceToken()
                                    self.persistFailedSaveIndexAsync(recoveryToken: token)
                                }
                                finishRetry(false)
                                return
                            }
                            if allowChangedMaterials && materialEditedDuringScan {
                                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                                self.mutateFailedReportSave(id) { item in
                                    item.lastRetryErrorKey = "The draft changed while preparing the current version. Try again to save the latest text."
                                }
                                finishRetry(false)
                                return
                            }
                            // H30-02: Bind approval to the exact material version seen at the warning.
                            if allowChangedMaterials,
                               let reviewedDigest = currentEntry.lastReviewedMaterialVersionDigest,
                               reviewedDigest != supplement.persistentMaterialVersionDigest {
                                DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .cancelled)
                                self.mutateFailedReportSave(id) { item in
                                    item.lastReviewedMaterialVersionDigest = supplement.persistentMaterialVersionDigest
                                    item.lastRetryErrorKey = "The draft changed while preparing the current version. Try again to save the latest text."
                                }
                                finishRetry(false)
                                return
                            }
                            let effectiveBase = capturedLiveParent?.baseBody ?? baseSnapshot
                            performWrite(currentEntry, effectiveBase + (supplement.markdown ?? ""), .retireRow)
                        case .failure:
                            DestinationPublicationQueue.shared.cancelTicket(ticket, outcome: .failed)
                            self.mutateFailedReportSave(id) { item in
                                item.materialReadFailed = true
                                item.lastRetryErrorKey = "Could not read reproduction materials for the oldest draft. You can still copy or save the report text alone, or try full recovery again."
                            }
                            if currentEntry.spilledSnapshotURL != nil {
                                let token = self.beginRecoveryPersistenceToken()
                                self.persistFailedSaveIndexAsync(recoveryToken: token)
                            }
                            finishRetry(false)
                        }
                    }
                }
            } else {
                performWrite(liveEntry, baseSnapshot, .retireRow)
            }
        }
    }

    var hasUserEditedDiagnostics: Bool {
        userEditedDiagnostics
    }

    /// Tracks per-row in-flight failed-report retry counts so UI buttons stay disabled while a
    /// save retry is actively running through publication (H34-03).
    @Published private(set) var inFlightFailedSaveRetryIDs: Set<UUID> = []
    private var inFlightFailedSaveRetryCountByID: [UUID: Int] = [:]

    private func beginFailedSaveRetryTracking(for id: UUID) {
        inFlightFailedSaveRetryCountByID[id, default: 0] += 1
        inFlightFailedSaveRetryIDs.insert(id)
    }

    private func endFailedSaveRetryTracking(for id: UUID) {
        let remaining = max(0, (inFlightFailedSaveRetryCountByID[id] ?? 1) - 1)
        if remaining == 0 {
            inFlightFailedSaveRetryCountByID.removeValue(forKey: id)
            inFlightFailedSaveRetryIDs.remove(id)
        } else {
            inFlightFailedSaveRetryCountByID[id] = remaining
        }
    }

    /// Durably persists unsaved active and archived general report drafts (merging any closed
    /// in-memory materials or verified closed disk backings) into the private recovery store
    /// before app quit or Restart Now without creating redundant conflicting copies (H34-02, H35-05, H-01).
    @discardableResult
    func persistUnsavedDraftsOnTermination() -> UInt64? {
        persistUnsavedDraftsOnTerminationWithHandledIDs().batchID
    }

    /// Returns BOTH the tracked termination batch ID and the exact set of incident IDs handled by
    /// the parent pass so `persistClosedPreservedMaterialsOnTermination(excluding:)` never queues
    /// a stale cached copy behind a newer merged parent save or an in-flight discard (H-01, R41 F-05).
    func persistUnsavedDraftsOnTerminationWithHandledIDs() -> (batchID: UInt64?, handledIDs: Set<UUID>) {
        var persistedAny = false
        var handledIDs = Set<UUID>()
        // R41 F-05: Exclude any incident currently being discarded so Quit waits on the discard's
        // cleanup token instead of queuing a fresh spill write behind it on the serial worker queue!
        var pendingDiscardIDs = discardingRecoveredDraftIDs
        if isDiscardingDraft, let discardingID = activeDiscardContext?.incidentID {
            pendingDiscardIDs.insert(discardingID)
        }
        handledIDs.formUnion(pendingDiscardIDs)
        if !pendingDiscardIDs.contains(trackingIncident.id),
           !FeedbackMaterialWindow.hasOpenRetainedWindow(for: trackingIncident.id) {
            if hasUnsavedEditableContent {
                handledIDs.insert(trackingIncident.id)
                if FeedbackMaterialWindow.persistGeneralDraftOnTermination(
                    incidentID: trackingIncident.id,
                    notes: notes,
                    notesEditRevision: notesEditRevision,
                    includeDiagnostics: includeDiagnostics,
                    diagnosticsEditRevision: diagnosticsEditRevision,
                    diagnosticsContentRevision: diagnosticsContentRevision,
                    explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                    userEditedDiagnostics: userEditedDiagnostics,
                    customDiagnostics: userEditedDiagnostics ? diagnostics : nil
                ) {
                    persistedAny = true
                }
            } else {
                // R60 H-F02: Reconcile any closed parent-only cache when the user cleared the live
                // report so termination never writes cleared notes from a stale closed cache.
                FeedbackMaterialWindow.syncLiveParentDraftIncludingClosed(makeMaterialDraft())
                if !FeedbackMaterialWindow.hasUserEditedMaterials(for: trackingIncident.id) {
                    handledIDs.insert(trackingIncident.id)
                }
            }
        }
        for archived in previousDrafts {
            guard !pendingDiscardIDs.contains(archived.id) else { continue }
            let hasContent = !archived.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || archived.userEditedDiagnostics
                || FeedbackMaterialWindow.hasClosedPreservedState(for: archived.id)
                || FeedbackMaterialWindow.hasClosedVerifiedBacking(for: archived.id)
            guard hasContent, !FeedbackMaterialWindow.hasOpenRetainedWindow(for: archived.id) else { continue }
            handledIDs.insert(archived.id)
            if FeedbackMaterialWindow.persistGeneralDraftOnTermination(
                incidentID: archived.id,
                notes: archived.notes,
                notesEditRevision: archived.notesEditRevision,
                includeDiagnostics: archived.includeDiagnostics,
                diagnosticsEditRevision: archived.diagnosticsEditRevision,
                diagnosticsContentRevision: archived.diagnosticsContentRevision,
                explicitDiagnosticsChoice: archived.explicitDiagnosticsChoice,
                userEditedDiagnostics: archived.userEditedDiagnostics,
                customDiagnostics: archived.userEditedDiagnostics ? archived.diagnostics : nil
            ) {
                persistedAny = true
            }
        }
        return (persistedAny ? FeedbackMaterialWindow.capturePendingSpillSaveBatchID() : nil, handledIDs)
    }

    var hasUnsavedEditableContent: Bool {
        !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || userEditedDiagnostics
            || FeedbackMaterialWindow.hasUserEditedMaterials(for: trackingIncident.id)
    }

    /// Injectable hooks for testing coordinated parent Discard Draft, failure reporting, and
    /// 11th-draft eviction prompts (H16-18, H17-03, H17-17, H17-44).
    var confirmDiscardUnresolvedMaterialsForTesting: ((UUID) -> Bool)?
    var confirmDiscardPostFailureEditsForTesting: ((UUID) -> Bool)?
    var onDiscardMaterialsFailedForTesting: ((Error) -> Void)?
    var discardFailureReportHandlerForTesting: ((IncidentDraft, Bool) -> Void)?
    var confirmOldestDraftEvictionForTesting: ((ArchivedDraft) -> DraftEvictionChoice)?
    var saveArchivedDraftDestinationProviderForTesting: ((ArchivedDraft) -> URL?)?
    var archivedDraftWriterForTesting: ((String, URL) throws -> Void)?
    /// Injectable replacement confirmation provider for report/archive save flows (`H28-04`).
    var replaceConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?

    /// Unlocks a stalled parent `Discard Draft` operation when app termination is cancelled or the
    /// bounded discard deadline expires so rescue actions (Copy, Save, Edit, Retry Discard) become
    /// immediately available while keeping the captured report and materials recoverable and fencing
    /// late cleanup callbacks against clearing newer edits (H24-15).
    func thawAfterCancelledTermination() {
        guard isDiscardingDraft else { return }
        unwindStalledOrCancelledDiscard(error: NSError(domain: NSPOSIXErrorDomain, code: Int(ECANCELED)))
    }

    private func unwindStalledOrCancelledDiscard(error: Error) {
        guard isDiscardingDraft, let ctx = activeDiscardContext else { return }
        activeDiscardWatchdog?.cancel()
        activeDiscardWatchdog = nil
        activeDiscardContext = nil
        discardOperationGeneration &+= 1
        isDiscardingDraft = false
        discardingIncidentID = nil
        FeedbackMaterialWindow.unwindStalledDiscard(for: ctx.incidentID, workerID: ctx.workerID)
        let incident = ErrorFeedback.capture(.fileRead, error: error, reason: .operationFailed, stage: "material-discard", useCachedPreferences: true)
        let failureDraft = IncidentDraft(incident)
        failureDraft.includeDocument = false
        failureDraft.materialContext = nil
        failureDraft.includeDiagnostics = includeDiscardFailureDiagnostics
        discardFailuresByIncidentID[ctx.incidentID] = ScopedDiscardFailure(
            ownerIncidentID: ctx.incidentID,
            capturedNotesRevision: ctx.notesRev,
            capturedDiagnosticsRevision: ctx.diagRev,
            capturedUserDiagnosticsRevision: ctx.userDiagRev,
            capturedMaterialRevision: ctx.materialRev,
            failureDraft: failureDraft
        )
        if trackingIncident.id == ctx.incidentID {
            setManagedStatusKey("Could not remove saved reproduction drafts from disk. Keep this report and try again.")
        }
        onDiscardMaterialsFailedForTesting?(error)
        ctx.onFinished(false)
    }

    /// Discards the active draft together with any open or archived local reproduction materials
    /// for its incident UUID, locking edits with a bounded operation deadline and thaw recovery on
    /// cancelled quit so stalled cleanup never strands rescue actions, and reconciling late callbacks
    /// against the original generation and revisions so newer edits can never be wiped (H16-18, H17-03, H17-44, H19-06, H19-08, H24-15).
    func discardCurrentDraft(
        followUp: FeedbackFollowUpController? = nil,
        originalBaseline: (notesRev: UInt64, diagRev: UInt64, userDiagRev: UInt64, materialRev: UInt64)? = nil,
        onFinished: @escaping (Bool) -> Void
    ) {
        guard !isDiscardingDraft else {
            onFinished(false)
            return
        }
        let resolvedFollowUp = followUp ?? .shared
        let oldID = trackingIncident.id
        let capturedNotesRev = originalBaseline?.notesRev ?? notesEditRevision
        let capturedDiagRev = originalBaseline?.diagRev ?? diagnosticsEditRevision
        let capturedUserDiagRev = originalBaseline?.userDiagRev ?? userDiagnosticsEditRevision
        let capturedMaterialRev = originalBaseline?.materialRev ?? FeedbackMaterialWindow.currentMaterialEditRevision(for: oldID)
        if FeedbackMaterialWindow.hasUnresolvedAlternateOrProtectedMaterials(for: oldID) {
            let confirmed: Bool
            if let hook = confirmDiscardUnresolvedMaterialsForTesting {
                confirmed = hook(oldID)
            } else if FeedbackPanelStyle.isRunningUnderXCTest {
                confirmed = true
            } else {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = ErrorFeedback.text("Discard saved reproduction drafts?")
                alert.informativeText = ErrorFeedback.text("This report has unresolved or alternate saved reproduction drafts on disk. Discarding the draft will permanently remove those local files.")
                alert.addButton(withTitle: ErrorFeedback.text("Discard Draft"))
                alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
                confirmed = (alert.runModal() == .alertFirstButtonReturn)
            }
            guard confirmed else {
                onFinished(false)
                return
            }
        }
        isDiscardingDraft = true
        discardingIncidentID = oldID
        discardOperationGeneration &+= 1
        let capturedDiscardGen = discardOperationGeneration
        // Invalidate outstanding automatic diagnostic generation tokens immediately at discard
        // start so a late Quick Look summary can never defeat a confirmed discard (H18-17).
        diagnosticRequestGeneration &+= 1
        archiveMutationGeneration &+= 1
        discardFailuresByIncidentID.removeValue(forKey: oldID)
        activeDiscardWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.discardOperationGeneration == capturedDiscardGen, self.isDiscardingDraft else { return }
                self.unwindStalledOrCancelledDiscard(error: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            }
        }
        activeDiscardWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.discardOperationTimeout, execute: watchdog)

        var launchedWorkerID: UUID? = nil
        activeDiscardContext = (
            generation: capturedDiscardGen,
            incidentID: oldID,
            notesRev: capturedNotesRev,
            diagRev: capturedDiagRev,
            userDiagRev: capturedUserDiagRev,
            materialRev: capturedMaterialRev,
            workerID: nil,
            onFinished: onFinished
        )
        // Execute cleanup completion synchronously on MainActor BEFORE FeedbackMaterialWindow
        // finishes its tracked cleanup token so `resolvedFollowUp.untrack(oldID)` is visible to
        // Quit's follow-up persistence recheck with zero race gap (H19-08).
        launchedWorkerID = FeedbackMaterialWindow.discardArchivedMaterials(for: oldID) { [weak self] removed, error in
            MainActor.assumeIsolated {
                guard let self else {
                    onFinished(false)
                    return
                }
                guard self.discardOperationGeneration == capturedDiscardGen else {
                    // H24-15: Timed-out or quit-thawed parent discard finished late!
                    // Reconcile cleanup status without EVER clearing newer user edits or
                    // double-invoking `onFinished`!
                    if removed {
                        self.discardFailuresByIncidentID.removeValue(forKey: oldID)
                        if self.trackingIncident.id == oldID {
                            let unchangedSinceOriginal = (
                                self.notesEditRevision == capturedNotesRev
                                    && self.diagnosticsEditRevision == capturedDiagRev
                                    && self.userDiagnosticsEditRevision == capturedUserDiagRev
                            )
                            resolvedFollowUp.untrack(oldID)
                            if !unchangedSinceOriginal {
                                // Keep newer edits untouched under a fresh incident UUID so the
                                // late callback can never clear edits made after thawing!
                                self.isRestoringOrResetting = true
                                let lang = self.languagePreferenceProvider()
                                self.trackingIncident = ErrorIncident(
                                    kind: .general,
                                    source: .app,
                                    phase: .started,
                                    environment: DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: lang)
                                )
                                DiagnosticEnvironment.refreshAsync(languagePreference: lang) { _ in }
                                self.currentDraftArchiveOrder = nil
                                self.isRestoringOrResetting = false
                            }
                            if self.statusKey == "Could not remove saved reproduction drafts from disk. Keep this report and try again." {
                                self.setManagedStatusKey(nil)
                            }
                        }
                    }
                    return
                }
                self.activeDiscardWatchdog?.cancel()
                self.activeDiscardWatchdog = nil
                self.activeDiscardContext = nil
                self.isDiscardingDraft = false
                self.discardingIncidentID = nil
                guard removed else {
                    let incident = ErrorFeedback.capture(.fileRead, error: error, reason: .operationFailed, stage: "material-discard", useCachedPreferences: true)
                    let failureDraft = IncidentDraft(incident)
                    failureDraft.includeDocument = false
                    failureDraft.materialContext = nil
                    failureDraft.includeDiagnostics = self.includeDiscardFailureDiagnostics
                    self.discardFailuresByIncidentID[oldID] = ScopedDiscardFailure(
                        ownerIncidentID: oldID,
                        capturedNotesRevision: capturedNotesRev,
                        capturedDiagnosticsRevision: capturedDiagRev,
                        capturedUserDiagnosticsRevision: capturedUserDiagRev,
                        capturedMaterialRevision: capturedMaterialRev,
                        failureDraft: failureDraft
                    )
                    if self.trackingIncident.id == oldID {
                        let key = "Could not remove saved reproduction drafts from disk. Keep this report and try again."
                        self.setManagedStatusKey(key)
                    }
                    if let error { self.onDiscardMaterialsFailedForTesting?(error) }
                    onFinished(false)
                    return
                }
                self.discardFailuresByIncidentID.removeValue(forKey: oldID)
                if self.trackingIncident.id == oldID {
                    let unchangedSinceOriginal = (
                        self.notesEditRevision == capturedNotesRev
                            && self.diagnosticsEditRevision == capturedDiagRev
                            && self.userDiagnosticsEditRevision == capturedUserDiagRev
                    )
                    resolvedFollowUp.untrack(oldID)
                    if unchangedSinceOriginal {
                        self.reset()
                        onFinished(true)
                    } else {
                        // Preserve newer user notes/diagnostics under a fresh incident UUID instead
                        // of wiping edits made while cleanup waited or after a prior failure (H17-03, H19-06).
                        self.isRestoringOrResetting = true
                        let lang = self.languagePreferenceProvider()
                        self.trackingIncident = ErrorIncident(
                            kind: .general,
                            source: .app,
                            phase: .started,
                            environment: DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: lang)
                        )
                        DiagnosticEnvironment.refreshAsync(languagePreference: lang) { _ in }
                        self.currentDraftArchiveOrder = nil
                        self.isRestoringOrResetting = false
                        onFinished(false)
                    }
                    return
                }
                onFinished(true)
            }
        }
        if activeDiscardContext?.generation == capturedDiscardGen {
            activeDiscardContext?.workerID = launchedWorkerID
        }
    }

    @discardableResult
    func applyGeneratedDiagnostics(_ generated: String) -> (incidentID: UUID, generation: UInt64) {
        let changed = !diagnostics.utf8.elementsEqual(generated.utf8) || userEditedDiagnostics || !hasInitializedDiagnostics
        isApplyingGeneratedDiagnostics = true
        diagnosticRequestGeneration &+= 1
        lastGeneratedDiagnostics = generated
        diagnostics = generated
        hasInitializedDiagnostics = true
        userEditedDiagnostics = false
        isApplyingGeneratedDiagnostics = false
        if changed {
            // Version generated/reset diagnostic content separately from the inclusion toggle
            // and push to any open materials window immediately (H11-01).
            diagnosticsContentRevision = ErrorFeedback.nextEditRevision(for: trackingIncident.id)
            refreshBrowserActionFailureAfterGeneratedDiagnosticsIfNeeded()
            notifyOpenMaterialsWindow()
        }
        return (trackingIncident.id, diagnosticRequestGeneration)
    }

    /// Appends late async Quick Look diagnostic summary only if incident ID, request generation,
    /// user-edit flag, and base text all match (H8-26, H9-49, H22-37).
    func appendAsyncDiagnosticsIfUnedited(
        _ summary: String,
        expectingBase expectedBase: String,
        incidentID: UUID? = nil,
        generation: UInt64? = nil
    ) {
        guard !isDiscardingDraft else { return }
        if let incidentID, trackingIncident.id != incidentID { return }
        if let generation, diagnosticRequestGeneration != generation { return }
        guard !userEditedDiagnostics, hasInitializedDiagnostics, diagnostics.utf8.elementsEqual(expectedBase.utf8) else { return }
        let updated = expectedBase + summary
        guard !updated.utf8.elementsEqual(diagnostics.utf8) else { return }
        isApplyingGeneratedDiagnostics = true
        lastGeneratedDiagnostics = updated
        diagnostics = updated
        isApplyingGeneratedDiagnostics = false
        diagnosticsContentRevision = ErrorFeedback.nextEditRevision(for: trackingIncident.id)
        refreshBrowserActionFailureAfterGeneratedDiagnosticsIfNeeded()
        notifyOpenMaterialsWindow()
    }

    /// Replaces auto-generated diagnostics after a non-blocking async preference refresh ONLY if
    /// incident ID, request generation, and manual user-edit guard all remain untouched (R41 F-10).
    func replaceAsyncGeneratedDiagnosticsIfUnedited(
        _ updated: String,
        expectingIncidentID incidentID: UUID,
        generation: UInt64
    ) {
        guard !isDiscardingDraft,
              trackingIncident.id == incidentID,
              diagnosticRequestGeneration == generation,
              !userEditedDiagnostics,
              hasInitializedDiagnostics,
              !updated.utf8.elementsEqual(diagnostics.utf8) else { return }
        isApplyingGeneratedDiagnostics = true
        lastGeneratedDiagnostics = updated
        diagnostics = updated
        isApplyingGeneratedDiagnostics = false
        diagnosticsContentRevision = ErrorFeedback.nextEditRevision(for: trackingIncident.id)
        refreshBrowserActionFailureAfterGeneratedDiagnosticsIfNeeded()
        notifyOpenMaterialsWindow()
    }

    private var clearSettingsHistoryRequestID: UInt64 = 0

    @discardableResult
    func beginClearSettingsHistoryRequest() -> UInt64 {
        clearSettingsHistoryRequestID &+= 1
        // H22-38: Invalidate any in-flight pre-clear automatic diagnostic enrichment immediately!
        diagnosticRequestGeneration &+= 1
        return clearSettingsHistoryRequestID
    }

    /// Applies the outcome of Clear Settings History as a settings-level operation so switching
    /// drafts (A -> B) while clearing never swallows a failure or overwrites edits in B, while
    /// separating purely auto-generated enrichment from manual user diagnostic edits so cleared
    /// history is never retained in unedited diagnostics (H7-15, H12-27, H21-08, H22-38).
    func applyClearSettingsHistoryResult(
        cleared: Bool,
        expectingIncidentID: UUID? = nil,
        requestID: UInt64? = nil,
        expectingDiagnosticsContentRevision: UInt64? = nil,
        expectingUserDiagnosticsEditRevision: UInt64? = nil,
        regenerate: () -> Void
    ) {
        if let requestID, requestID != clearSettingsHistoryRequestID { return }
        if !cleared {
            let incident = ErrorFeedback.capture(.general, reason: .operationFailed, stage: "history-clear", useCachedPreferences: true)
            let failureDraft = IncidentDraft(incident)
            failureDraft.includeDiagnostics = includeClearFailureDiagnostics
            settingsHistoryClearFailure = failureDraft
            setManagedStatusKey("Could not clear settings history on disk. Try again or check disk permissions.")
            return
        }
        settingsHistoryClearFailure = nil
        // R41 F-15, R42 Host F-05 & R60 H-F08: Invalidate ALL untouched generated diagnostic
        // snapshots across EVERY archived draft (not just the originating draft), advance each
        // affected `diagnosticsContentRevision`, and synchronize any open or closed materials
        // owner so restoring another draft never copies cleared settings history, while preserving
        // manual user diagnostic redactions verbatim!
        for archivedIdx in previousDrafts.indices {
            let archived = previousDrafts[archivedIdx]
            let archivedUserUnedited: Bool
            if archived.id == expectingIncidentID, let expectedUserRev = expectingUserDiagnosticsEditRevision {
                archivedUserUnedited = !archived.userEditedDiagnostics && archived.userDiagnosticsEditRevision == expectedUserRev
            } else {
                archivedUserUnedited = !archived.userEditedDiagnostics
            }
            if archivedUserUnedited {
                let nextContentRev = ErrorFeedback.nextEditRevision(for: archived.id)
                previousDrafts[archivedIdx] = ArchivedDraft(
                    incident: archived.incident,
                    notes: archived.notes,
                    diagnostics: "",
                    includeDiagnostics: archived.includeDiagnostics,
                    notesEditRevision: archived.notesEditRevision,
                    diagnosticsEditRevision: archived.diagnosticsEditRevision,
                    diagnosticsContentRevision: nextContentRev,
                    userDiagnosticsEditRevision: archived.userDiagnosticsEditRevision,
                    explicitDiagnosticsChoice: archived.explicitDiagnosticsChoice,
                    userEditedDiagnostics: false,
                    needsDiagnosticsRegeneration: true,
                    archivedAtOrder: archived.archivedAtOrder
                )
                if let syncedDraft = liveMaterialDraft(for: archived.id) {
                    FeedbackMaterialWindow.syncLiveParentDraftIncludingClosed(syncedDraft)
                }
            }
        }
        let matchesOriginDraft = (expectingIncidentID == nil || trackingIncident.id == expectingIncidentID)
        // H22-38: Compare user edit revision separately from auto-generated enrichment revision!
        let userEditsUnchanged: Bool
        if matchesOriginDraft {
            if let expectedUserRev = expectingUserDiagnosticsEditRevision {
                userEditsUnchanged = (userDiagnosticsEditRevision == expectedUserRev)
            } else if let expectedContentRev = expectingDiagnosticsContentRevision {
                userEditsUnchanged = !hasUserEditedDiagnostics || (diagnosticsContentRevision == expectedContentRev)
            } else {
                userEditsUnchanged = true
            }
        } else {
            userEditsUnchanged = !hasUserEditedDiagnostics
        }
        if !hasUserEditedDiagnostics && userEditsUnchanged {
            regenerate()
            setManagedStatusKey("Settings history cleared.")
        } else if matchesOriginDraft && hasUserEditedDiagnostics {
            setManagedStatusKey("Settings history cleared. Your edited diagnostic text was preserved.")
        } else {
            // Preserve the active draft's edited diagnostics untouched while reporting that the
            // settings-level history clear succeeded (H21-08).
            setManagedStatusKey("Settings history cleared.")
        }
    }

    var fullReport: String {
        let header = "Incident: \(trackingIncident.id.uuidString)\n"
        return header + notes + (includeDiagnostics ? "\n\n" + diagnostics : "")
    }

    /// Propagates live general-form edits (including diagnostics opt-out and redaction) to any
    /// already-open materials window for the same incident so stale diagnostics are never packaged (H10-02).
    private func notifyOpenMaterialsWindow() {
        FeedbackMaterialWindow.syncLiveParentDraftIfOpen(makeMaterialDraft())
    }

    func hasLiveParentReportSnapshot(for incidentID: UUID) -> Bool {
        liveParentReportSnapshot(for: incidentID) != nil
    }

    /// Returns a coherent live/archived parent report snapshot + revision triple for `incidentID`
    /// so "Copy/Save Current Version" never combines current materials with stale failure-time parent
    /// text or a stale diagnostics opt-in (H29-11).
    private func liveParentReportSnapshot(for incidentID: UUID) -> (
        baseBody: String,
        notes: String,
        includeDiagnostics: Bool,
        diagnostics: String,
        notesRev: UInt64,
        diagRev: UInt64,
        diagContentRev: UInt64
    )? {
        if trackingIncident.id == incidentID {
            let header = "Incident: \(trackingIncident.id.uuidString)\n"
            let body = header + notes + (includeDiagnostics ? "\n\n" + diagnostics : "")
            return (body, notes, includeDiagnostics, diagnostics, notesEditRevision, diagnosticsEditRevision, diagnosticsContentRevision)
        }
        if let archived = previousDrafts.first(where: { $0.id == incidentID }) {
            let header = "Incident: \(archived.incident.id.uuidString)\n"
            let body = header + archived.notes + (archived.includeDiagnostics ? "\n\n" + archived.diagnostics : "")
            return (body, archived.notes, archived.includeDiagnostics, archived.diagnostics, archived.notesEditRevision, archived.diagnosticsEditRevision, archived.diagnosticsContentRevision)
        }
        return nil
    }

    /// Returns a live snapshot for `incidentID` if this store currently holds that active draft (or an archived draft),
    /// enabling `FeedbackMaterialWindow` to merge latest parent edits before Save ZIP or Open Feedback Page (H10-02).
    func liveMaterialDraft(for incidentID: UUID) -> IncidentDraft? {
        if trackingIncident.id == incidentID {
            return makeMaterialDraft()
        }
        if let archived = previousDrafts.first(where: { $0.id == incidentID }) {
            let incidentDraft = IncidentDraft(archived.incident)
            incidentDraft.restoreNotes(archived.notes)
            incidentDraft.textEditRevision = archived.notesEditRevision
            incidentDraft.includeDiagnostics = archived.includeDiagnostics
            incidentDraft.customDiagnostics = archived.diagnostics
            incidentDraft.diagnosticsEditRevision = archived.diagnosticsEditRevision
            incidentDraft.diagnosticsContentRevision = archived.diagnosticsContentRevision
            incidentDraft.explicitDiagnosticsChoice = archived.explicitDiagnosticsChoice
            incidentDraft.userEditedDiagnostics = archived.userEditedDiagnostics
            return incidentDraft
        }
        return nil
    }

    func makeMaterialDraft() -> IncidentDraft {
        let incidentDraft = IncidentDraft(trackingIncident)
        incidentDraft.restoreNotes(notes)
        incidentDraft.textEditRevision = notesEditRevision
        incidentDraft.includeDiagnostics = includeDiagnostics
        incidentDraft.customDiagnostics = diagnostics
        incidentDraft.diagnosticsEditRevision = diagnosticsEditRevision
        incidentDraft.diagnosticsContentRevision = diagnosticsContentRevision
        incidentDraft.explicitDiagnosticsChoice = explicitDiagnosticsChoice
        incidentDraft.userEditedDiagnostics = userEditedDiagnostics
        return incidentDraft
    }

    func copyReport(using writer: (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }) -> Bool {
        if let conflict = activeRecoveredDraftConflict {
            setManagedStatusKey(conflict.messageKey)
            return false
        }
        latestCopyRequestID &+= 1
        let snapshot = fullReport
        if writer(snapshot) {
            if operationActionFailure?.kind == .copy {
                operationActionFailure = nil
            }
            if isLoadingActiveRecoveredDraft {
                setManagedStatusKey("Copied incomplete report. Previously saved draft is still loading from disk.")
            } else if hasUnresolvedRecoveredDraftLoadFailure {
                setManagedStatusKey("Copied incomplete report. Previously saved draft could not be loaded from disk.")
            } else {
                setManagedStatusKey("Report copied.")
            }
            return true
        } else {
            // H22-45 & R43 Host F-10: Freeze incident context & snapshot immediately using cached preferences.
            let incident = ErrorFeedback.capture(.copy, reason: .operationFailed, stage: "report-copy", useCachedPreferences: true)
            let failureDraft = IncidentDraft(incident)
            failureDraft.includeDocument = false
            failureDraft.materialContext = nil
            failureDraft.includeDiagnostics = true
            operationActionFailure = OperationActionFailure(
                originIncidentID: trackingIncident.id,
                originNotesRevision: notesEditRevision,
                originDiagnosticsRevision: diagnosticsEditRevision,
                originDiagnosticsContentRevision: diagnosticsContentRevision,
                kind: .copy,
                stage: "report-copy",
                messageKey: "Could not copy the report. Select the text or save it instead.",
                frozenReportSnapshot: snapshot,
                fallbackURL: nil,
                failureDraft: failureDraft,
                includeDiagnostics: true
            )
            setManagedStatusKey("Could not copy the report. Select the text or save it instead.")
            return false
        }
    }

    /// Opens the GitHub issue form for the active draft and freezes a contextual `.browser`
    /// incident on launch failure so users can copy, save, or report that exact failure in one
    /// action even after switching drafts or settings (H22-45).
    @discardableResult
    func openGitHubReport(
        followUp: FeedbackFollowUpController,
        using openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> Bool {
        if let conflict = activeRecoveredDraftConflict {
            setManagedStatusKey(conflict.messageKey)
            return false
        }
        let report = includeDiagnostics ? diagnostics : nil
        let snapshot = fullReport
        let link = FeedbackIssueLink.bug(
            version: DisplayVersion.text(in: .main) ?? "unknown",
            report: report,
            description: "Incident: \(trackingIncident.id.uuidString)\n" + notes
        )
        if openURL(link.url) {
            if operationActionFailure?.kind == .browser {
                operationActionFailure = nil
            }
            followUp.register(trackingIncident)
            setManagedStatusKey(link.omitted
                ? "GitHub opened with a shortened summary. Copy or save the full report if needed."
                : "GitHub opened. Review the form and submit when ready.")
            return true
        } else {
            let incident = ErrorFeedback.capture(.browser, reason: .operationFailed, stage: "report-browser", useCachedPreferences: true)
            let failureDraft = IncidentDraft(incident)
            failureDraft.includeDocument = false
            failureDraft.materialContext = nil
            failureDraft.includeDiagnostics = true
            operationActionFailure = OperationActionFailure(
                originIncidentID: trackingIncident.id,
                originNotesRevision: notesEditRevision,
                originDiagnosticsRevision: diagnosticsEditRevision,
                originDiagnosticsContentRevision: diagnosticsContentRevision,
                kind: .browser,
                stage: "report-browser",
                messageKey: "Could not open the browser. Copy the report or save it and try again.",
                frozenReportSnapshot: snapshot,
                fallbackURL: link.url,
                linkOmitted: link.omitted,
                failureDraft: failureDraft,
                includeDiagnostics: true
            )
            setManagedStatusKey("Could not open the browser. Copy the report or save it and try again.")
            return false
        }
    }

    /// Snapshots user input on `@MainActor` and writes the report on a background queue, updating
    /// `status` only if the originating draft is still active (H9-38). Binds `draftUnchanged` to
    /// save request ID AND archive generation so an older Save-and-New request can never reset a
    /// draft after the user switched A -> B -> A or started a newer save (H10-44, H22-39).
    /// Defaults `writer` to `nil` so production Save Report always enforces `writeAtomicWithExpectation` (H26-01).
    func saveReportAsync(
        to url: URL,
        writer: ((String, URL) throws -> Void)? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        saveReportAsyncDetailed(to: url, writer: writer) { ok, _ in
            completion?(ok)
        }
    }

    func saveReportAsync(
        to url: URL,
        writer: ((String, URL) throws -> Void)? = nil,
        allowIncompleteWhileLoading: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) {
        saveReportAsyncDetailed(
            to: url,
            writer: writer,
            allowIncompleteWhileLoading: allowIncompleteWhileLoading
        ) { ok, _ in
            completion?(ok)
        }
    }

    func saveReportAsyncDetailed(
        to url: URL,
        writer: ((String, URL) throws -> Void)? = nil,
        allowIncompleteWhileLoading: Bool = false,
        completion: ((Bool, Bool) -> Void)? = nil
    ) {
        // R42 Host F-14, R46 Host F-02 & R60 H-F09: Refuse saving a provisional/incomplete copy as
        // a complete report while an earlier saved draft is loading, conflicted, OR failed to load.
        if let conflict = activeRecoveredDraftConflict, !allowIncompleteWhileLoading {
            setManagedStatusKey(conflict.messageKey)
            completion?(false, false)
            return
        }
        let wasLoadingRecovered = isLoadingActiveRecoveredDraft
        let wasLoadFailureRecovered = hasUnresolvedRecoveredDraftLoadFailure
        if wasLoadingRecovered && !allowIncompleteWhileLoading {
            setManagedStatusKey("Previously saved draft is still loading from disk. Wait for it to finish before saving a complete report.")
            completion?(false, false)
            return
        }
        if wasLoadFailureRecovered && !allowIncompleteWhileLoading {
            setManagedStatusKey("Previously saved draft could not be loaded from disk. Retry loading or save an incomplete copy instead.")
            completion?(false, false)
            return
        }
        let savedIncompleteRecoveryCopy = wasLoadingRecovered || wasLoadFailureRecovered
        let snapshot = fullReport
        let expectedBytes = Data(snapshot.utf8)
        let capturedIncidentID = trackingIncident.id
        let capturedNotesRev = notesEditRevision
        let capturedDiagRev = diagnosticsEditRevision
        let capturedDiagContentRev = diagnosticsContentRevision
        let capturedArchiveGen = archiveMutationGeneration
        let defaultFilename = url.lastPathComponent.isEmpty ? "FluxMarkdown-report.md" : url.lastPathComponent
        latestSaveRequestID &+= 1
        let saveReqID = latestSaveRequestID
        let beforeHook = Self.beforeReportWriteHookForTesting
        let replaceConfirmProvider = replaceConfirmationProviderForTesting
        // Serialize report saves per destination with destination expectation captured at
        // confirmation so an independent file created/changed before execution is never overwritten (H11-16, H25-04, H28-04).
        let ticket = DestinationPublicationQueue.shared.reserveTicket(for: url)
        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: url) { [weak self] isSuperseded, expectation, selfPubRev, releaseQueue in
            if isSuperseded() {
                releaseQueue(.superseded, nil)
                Task { @MainActor in
                    completion?(false, false)
                }
                return
            }
            let resolvedExp: DestinationExpectation
            var resolveErr: Error? = nil
            if writer == nil {
                switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                    targetURL: url,
                    expectation: expectation,
                    selfPublishedRevision: selfPubRev,
                    hostWindow: nil,
                    confirmationProvider: replaceConfirmProvider
                ) {
                case .success(let exp):
                    resolvedExp = exp
                case .failure(let err):
                    if (err as? CocoaError)?.code == .userCancelled {
                        releaseQueue(.cancelled, nil)
                        Task { @MainActor in
                            completion?(false, false)
                        }
                        return
                    }
                    resolvedExp = expectation
                    resolveErr = err
                }
                if resolveErr == nil && isSuperseded() {
                    releaseQueue(.superseded, nil)
                    Task { @MainActor in
                        completion?(false, false)
                    }
                    return
                }
            } else {
                resolvedExp = expectation
            }
            let writeResult: Result<BoundedFileReader.FileRevisionSnapshot?, Error>
            if let resolveErr {
                writeResult = .failure(resolveErr)
            } else if resolvedExp == .captureTimedOut {
                writeResult = .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            } else if let writer {
                writeResult = Result {
                    try writer(snapshot, url)
                    return PrivateFileWriter.lstatRevision(at: url)
                }
            } else {
                beforeHook?(url)
                writeResult = Result {
                    try PrivateFileWriter.writeAtomicWithExpectation(
                        expectedBytes,
                        to: url,
                        expectation: resolvedExp,
                        selfPublishedRevision: selfPubRev
                    )
                }
            }
            let writeError: Error?
            let savedRev: BoundedFileReader.FileRevisionSnapshot?
            switch writeResult {
            case .success(let rev):
                if writer == nil {
                    if let verifiedRev = Self.verifyPublishedReportRevision(at: url, expectedBytes: expectedBytes, returnedRevision: rev) {
                        writeError = nil
                        savedRev = verifiedRev
                    } else {
                        writeError = DestinationPublicationError.destinationChanged
                        savedRev = nil
                    }
                } else {
                    writeError = nil
                    savedRev = rev
                }
            case .failure(let err):
                writeError = err
                savedRev = nil
            }
            let ok = (writeError == nil)
            let precomputedDigest = ok ? nil : FeedbackAttachmentClient.digest(expectedBytes)
            let precomputedBytes = ok ? nil : expectedBytes.count
            // H25-13: Register failed-report recovery spill/index write BEFORE releasing the
            // publication ticket so Quit waits through durable recovery index commit!
            let recoveryToken = ok ? nil : self?.beginRecoveryPersistenceToken()
            releaseQueue(ok ? .succeeded : .failed, savedRev)
            Task { @MainActor [weak self] in
                var draftUnchanged = false
                guard let self else {
                    completion?(ok, false)
                    return
                }
                if self.trackingIncident.id == capturedIncidentID {
                    let revisionsUnchanged = (
                        self.notesEditRevision == capturedNotesRev &&
                        self.diagnosticsEditRevision == capturedDiagRev &&
                        self.diagnosticsContentRevision == capturedDiagContentRev
                    )
                    // H22-39 & R60 H-F09: Destructive Save-and-New continuation requires latest save
                    // request ID, unchanged archive/active-draft generation, AND a complete (non-provisional) report!
                    draftUnchanged = !savedIncompleteRecoveryCopy
                        && revisionsUnchanged
                        && self.archiveMutationGeneration == capturedArchiveGen
                        && self.latestSaveRequestID == saveReqID
                    if self.latestSaveRequestID == saveReqID {
                        if ok {
                            if wasLoadFailureRecovered {
                                self.setManagedStatusKey("Saved an incomplete copy of your report. Previously saved draft could not be loaded from disk.")
                            } else if wasLoadingRecovered {
                                self.setManagedStatusKey("Saved an incomplete copy of your report. Previously saved draft is still loading from disk.")
                            } else {
                                self.setManagedStatusKey(
                                    revisionsUnchanged
                                        ? "Report saved."
                                        : "Saved an earlier snapshot of your report. Save again to include your latest edits."
                                )
                            }
                        } else {
                            self.setManagedStatusKey("Could not save the report. You can copy it instead.")
                        }
                    }
                }
                if !ok {
                    // Preserve per-attempt failure with frozen snapshot and frozen incident
                    // context even after switching drafts or starting another save; spill off-main (H18-14, H22-45, H24-20).
                    self.recordPreservedConflictIfNeeded(from: writeError, defaultFilename: defaultFilename)
                    let finalDraftUnchanged = draftUnchanged
                    self.appendFailedReportSave(
                        FailedReportSave(
                            id: UUID(),
                            originIncidentID: capturedIncidentID,
                            originNotesRevision: capturedNotesRev,
                            originDiagnosticsRevision: capturedDiagRev,
                            originDiagnosticsContentRevision: capturedDiagContentRev,
                            originSaveRequestID: saveReqID,
                            snapshot: snapshot,
                            snapshotDigestSHA256: precomputedDigest,
                            snapshotByteSize: precomputedBytes,
                            defaultFilename: defaultFilename,
                            isArchivedOldestDraft: false,
                            needsMaterialReassembly: false,
                            lastRetryErrorKey: nil,
                            error: writeError
                        ),
                        recoveryToken: recoveryToken,
                        onSpillSettled: {
                            completion?(false, finalDraftUnchanged)
                        }
                    )
                } else {
                    completion?(true, draftUnchanged)
                }
            }
        }
    }

    func reset() {
        let oldID = trackingIncident.id
        isRestoringOrResetting = true
        isApplyingGeneratedDiagnostics = true
        diagnosticRequestGeneration &+= 1
        archiveMutationGeneration &+= 1
        includeDiagnostics = true
        let resetLang = languagePreferenceProvider()
        trackingIncident = ErrorIncident(
            kind: .general,
            source: .app,
            phase: .started,
            environment: DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: resetLang)
        )
        DiagnosticEnvironment.refreshAsync(languagePreference: resetLang) { _ in }
        notes = ""
        diagnostics = ""
        lastGeneratedDiagnostics = ""
        setManagedStatusKey(nil)
        discardFailuresByIncidentID.removeValue(forKey: oldID)
        // R44 Host F-04: When `oldID` was just archived into `previousDrafts` (e.g. via New Report),
        // retain its active recovery tracking, watchdog, local-edit flags, and load-failure state so
        // an in-flight recovery retry rebases newly typed notes instead of reverting them to older
        // disk text, and switching back still exposes any unresolved incomplete-draft warning!
        let oldDraftStillArchived = previousDrafts.contains(where: { $0.id == oldID })
        if !oldDraftStillArchived {
            activeRecoveredDraftLoadWatchdogsByID.removeValue(forKey: oldID)?.cancel()
            loadingRecoveredDraftIDs.remove(oldID)
            expectedPersistedRecoveryDraftIDs.remove(oldID)
            localEditsDuringRecoveryByID.removeValue(forKey: oldID)
            recoveredDraftLoadFailures.removeValue(forKey: oldID)
            dismissedRecoveredDraftLoadFailures.removeValue(forKey: oldID)
            recoveredDraftConflictsByID.removeValue(forKey: oldID)
            recoveredDraftFailureIncludeDiagnosticsByID.removeValue(forKey: oldID)
            recoveredDraftLoadGenerationByID[oldID, default: 0] &+= 1
            settlePendingRecoveredDraftRetryCompletions(for: oldID, succeeded: false)
        }
        // H23-17: Clear scoped copy/browser recovery banner on reset/discard/new report so a
        // discarded report's prefilled GitHub URL or snapshot never survives onto another report!
        operationActionFailure = nil
        hasInitializedDiagnostics = false
        userEditedDiagnostics = false
        notesEditRevision = 0
        diagnosticsEditRevision = 0
        diagnosticsContentRevision = 0
        userDiagnosticsEditRevision = 0
        explicitDiagnosticsChoice = false
        currentDraftArchiveOrder = nil
        isApplyingGeneratedDiagnostics = false
        isRestoringOrResetting = false
    }

    private func allocateArchiveOrder(preserving existing: UInt64? = nil) -> UInt64 {
        if let existing {
            return existing
        }
        nextArchiveOrder &+= 1
        return nextArchiveOrder
    }

    /// Returns the oldest archived draft by true monotonic archive age (independent of restore
    /// cycling order) that would exceed the 10-draft archive cap if the current unsaved draft is archived (H17-17, H18-02).
    var oldestEvictableDraftIfStartingNewReport: ArchivedDraft? {
        guard hasUnsavedEditableContent else { return nil }
        let remainingAfterDedup = previousDrafts.filter { $0.id != trackingIncident.id }
        guard remainingAfterDedup.count >= Self.maxPreviousDraftCount else { return nil }
        return remainingAfterDedup.min { lhs, rhs in
            lhs.archivedAtOrder < rhs.archivedAtOrder
        }
    }

    /// Starts a fresh independent general report with a new incident UUID without untracking
    /// a previously opened pending report in `My Feedback` (H8-19). Never silently drops the oldest
    /// unsaved draft at the 10-draft boundary unless eviction was explicitly confirmed (H9-53, H17-17, H18-02).
    func startNewReport(
        preserveCurrent: Bool = true,
        allowEvictingOldest: Bool = false,
        evictingDraftID: UUID? = nil
    ) {
        guard !isDiscardingDraft else { return }
        archiveMutationGeneration &+= 1
        if preserveCurrent && hasUnsavedEditableContent {
            let order = allocateArchiveOrder(preserving: currentDraftArchiveOrder)
            let archived = ArchivedDraft(
                incident: trackingIncident,
                notes: notes,
                diagnostics: diagnostics,
                includeDiagnostics: includeDiagnostics,
                notesEditRevision: notesEditRevision,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                userDiagnosticsEditRevision: userDiagnosticsEditRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                userEditedDiagnostics: userEditedDiagnostics,
                archivedAtOrder: order
            )
            previousDrafts.removeAll { $0.id == archived.id }
            previousDrafts.insert(archived, at: 0)
            if allowEvictingOldest && previousDrafts.count > Self.maxPreviousDraftCount {
                // H27-01: Remove ONLY the explicitly approved evicted ID (or at most ONE oldest
                // draft when no ID was specified). Never loop over additional unapproved drafts
                // when temporary overflow exists after a material-conflict restore!
                if let evictingDraftID {
                    previousDrafts.removeAll { $0.id == evictingDraftID }
                } else if let oldest = previousDrafts.min(by: { $0.archivedAtOrder < $1.archivedAtOrder }) {
                    previousDrafts.removeAll { $0.id == oldest.id }
                } else {
                    previousDrafts.removeLast()
                }
            }
        }
        reset()
    }

    /// Starts a new report while checking the 10-draft archive cap: if archiving the current
    /// unsaved draft would exceed 10 entries, offers to save a copy (including independent local
    /// reproduction materials while respecting excluded diagnostics) or explicitly discard the
    /// oldest unsaved draft before rotating. Captures archive generation, oldest draft identity,
    /// and active revisions across async I/O so interleaved restores never evict a newer draft (H17-17, H18-02, H18-03, H18-14).
    func startNewReportWithEvictionCheck(preserveCurrent: Bool = true, completion: @escaping (Bool) -> Void) {
        guard !isDiscardingDraft else {
            completion(false)
            return
        }
        guard preserveCurrent else {
            startNewReport(preserveCurrent: false, allowEvictingOldest: false)
            completion(true)
            return
        }
        executeWithOldestDraftEvictionCheck(
            guardStillValid: { true },
            statusOnSavedAndCompleted: "Oldest draft saved. Started a new report.",
            commit: { [weak self] allowEvictingOldest, evictingDraftID in
                guard let self else { return false }
                self.startNewReport(
                    preserveCurrent: true,
                    allowEvictingOldest: allowEvictingOldest,
                    evictingDraftID: evictingDraftID
                )
                return true
            },
            completion: completion
        )
    }

    private func executeWithOldestDraftEvictionCheck(
        guardStillValid: @escaping () -> Bool,
        statusOnSavedAndCompleted: String,
        commit: @escaping (_ allowEvictingOldest: Bool, _ evictingDraftID: UUID?) -> Bool,
        completion: @escaping (Bool) -> Void
    ) {
        guard !isDiscardingDraft, guardStillValid() else {
            completion(false)
            return
        }
        guard let oldest = oldestEvictableDraftIfStartingNewReport else {
            let committed = commit(false, nil)
            completion(committed)
            return
        }
        let oldestHasMaterials = FeedbackMaterialWindow.hasUserEditedMaterials(for: oldest.id)
        let oldestHasSelectedResources = FeedbackMaterialWindow.hasSelectedResources(for: oldest.id)
        let choice: DraftEvictionChoice
        if let hook = confirmOldestDraftEvictionForTesting {
            choice = hook(oldest)
        } else if FeedbackPanelStyle.isRunningUnderXCTest {
            choice = .cancel
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = feedbackText("Archive limit reached")
            if oldestHasSelectedResources {
                alert.informativeText = feedbackText("Up to 10 previous unsaved drafts are kept in memory. The oldest draft references selected local resource files. Save Oldest Draft exports a text-only copy (report and Markdown text, listing resource names) and keeps the selected resources until you save a Reproduction ZIP or explicitly discard the draft.")
            } else if oldestHasMaterials {
                alert.informativeText = feedbackText("Up to 10 previous unsaved drafts are kept in memory. The oldest draft includes attached reproduction materials. Save a complete local copy (including its reproduction materials) or discard it before starting a new report.")
            } else {
                alert.informativeText = feedbackText("Up to 10 previous unsaved drafts are kept in memory. Save a copy of the oldest unsaved draft or discard it before starting a new report.")
            }
            alert.addButton(withTitle: feedbackText("Save Oldest Draft…"))
            alert.addButton(withTitle: feedbackText("Discard Oldest Draft"))
            alert.addButton(withTitle: feedbackText("Cancel"))
            switch alert.runModal() {
            case .alertFirstButtonReturn: choice = .saveAndDiscardOldest
            case .alertSecondButtonReturn: choice = .discardOldest
            default: choice = .cancel
            }
        }
        switch choice {
        case .cancel:
            completion(false)
        case .discardOldest:
            guard !isDiscardingDraft, guardStillValid() else {
                completion(false)
                return
            }
            let evictedID = oldest.id
            let evictedLabel = String(evictedID.uuidString.prefix(8))
            let hadAnyEvictedState = oldestHasMaterials || FeedbackMaterialWindow.hasAnyTrackedMaterialOrPreservedState(for: evictedID)
            let committed = commit(true, evictedID)
            if committed && hadAnyEvictedState {
                scheduleEvictedMaterialCleanup(for: evictedID, label: evictedLabel)
            }
            completion(committed)
        case .saveAndDiscardOldest:
            let dest: URL?
            if let provider = saveArchivedDraftDestinationProviderForTesting {
                dest = provider(oldest)
            } else {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "FluxMarkdown-oldest-draft.md"
                panel.allowedFileTypes = ["md"]
                dest = (panel.runModal() == .OK) ? panel.url : nil
            }
            guard let url = dest else {
                completion(false)
                return
            }
            // H19-03, H25-04: Reserve publication ticket WITH destination expectation immediately
            // at confirmation BEFORE any async material reading so Quit waits, newer saves supersede,
            // and independent files created/modified at `url` are never silently overwritten!
            let pubTicket = DestinationPublicationQueue.shared.reserveTicket(for: url)
            let oldestID = oldest.id
            let oldestLabel = String(oldestID.uuidString.prefix(8))
            let oldestNotesRev = oldest.notesEditRevision
            let oldestDiagRev = oldest.diagnosticsEditRevision
            let oldestDiagContentRev = oldest.diagnosticsContentRevision
            let oldestHasExcludedEditedDiagnostics = oldest.hasExcludedUserEditedDiagnostics
            let initialMaterialEditRev = FeedbackMaterialWindow.currentMaterialEditRevision(for: oldestID)
            let activeID = trackingIncident.id
            let activeNotesRev = notesEditRevision
            let activeDiagRev = diagnosticsEditRevision
            let activeUserDiagRev = userDiagnosticsEditRevision
            let capturedArchiveGen = archiveMutationGeneration
            let baseReportBody = oldest.fullReport
            let defaultFilename = url.lastPathComponent.isEmpty ? "FluxMarkdown-oldest-draft.md" : url.lastPathComponent
            let customArchivedWriter = archivedDraftWriterForTesting
            let beforeHook = Self.beforeReportWriteHookForTesting
            let replaceConfirmProvider = replaceConfirmationProviderForTesting

            let writeExportBody: (String, Bool, UInt64, Bool, Bool, Bool, Bool, FeedbackMaterialWindow.ExportedMaterialInventory?) -> Void = { [weak self] reportBody, hadIncludedMaterials, capturedMaterialEditRev, hadSelectedResources, hadDistinctAlternateDiagnostics, hadUncoveredIndependentNotes, hadUncoveredRawSlots, exportedInventory in
                let reportBytes = Data(reportBody.utf8)
                DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: pubTicket, to: url) { [weak self] isSuperseded, expectation, selfPubRev, releaseQueue in
                    if isSuperseded() {
                        let precomputedDigest = FeedbackAttachmentClient.digest(reportBytes)
                        let precomputedBytes = reportBytes.count
                        let recoveryToken = self?.beginRecoveryPersistenceToken()
                        releaseQueue(.superseded, nil)
                        Task { @MainActor [weak self] in
                            if let self {
                                // Keep the superseded archive draft recoverable without overwriting the newer save (H19-03).
                                self.appendFailedReportSave(
                                    FailedReportSave(
                                        id: UUID(),
                                        originIncidentID: oldestID,
                                        originNotesRevision: oldestNotesRev,
                                        originDiagnosticsRevision: oldestDiagRev,
                                        originDiagnosticsContentRevision: oldestDiagContentRev,
                                        originSaveRequestID: 0,
                                        snapshot: reportBody,
                                        snapshotDigestSHA256: precomputedDigest,
                                        snapshotByteSize: precomputedBytes,
                                        defaultFilename: defaultFilename,
                                        isArchivedOldestDraft: true,
                                        needsMaterialReassembly: false,
                                        lastRetryErrorKey: nil,
                                        error: nil
                                    ),
                                    recoveryToken: recoveryToken,
                                    onSpillSettled: { completion(false) }
                                )
                            } else {
                                completion(false)
                            }
                        }
                        return
                    }
                    let resolvedExp: DestinationExpectation
                    var resolveErr: Error? = nil
                    if customArchivedWriter == nil {
                        switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                            targetURL: url,
                            expectation: expectation,
                            selfPublishedRevision: selfPubRev,
                            hostWindow: nil,
                            confirmationProvider: replaceConfirmProvider
                        ) {
                        case .success(let exp):
                            resolvedExp = exp
                        case .failure(let err):
                            if (err as? CocoaError)?.code == .userCancelled {
                                releaseQueue(.cancelled, nil)
                                Task { @MainActor in completion(false) }
                                return
                            }
                            resolvedExp = expectation
                            resolveErr = err
                        }
                        if resolveErr == nil && isSuperseded() {
                            releaseQueue(.superseded, nil)
                            Task { @MainActor in completion(false) }
                            return
                        }
                    } else {
                        resolvedExp = expectation
                    }
                    let writeResult: Result<BoundedFileReader.FileRevisionSnapshot?, Error>
                    if let resolveErr {
                        writeResult = .failure(resolveErr)
                    } else if resolvedExp == .captureTimedOut {
                        writeResult = .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
                    } else if let customArchivedWriter {
                        writeResult = Result {
                            try customArchivedWriter(reportBody, url)
                            return PrivateFileWriter.lstatRevision(at: url)
                        }
                    } else {
                        beforeHook?(url)
                        writeResult = Result {
                            try PrivateFileWriter.writeAtomicWithExpectation(
                                reportBytes,
                                to: url,
                                expectation: resolvedExp,
                                selfPublishedRevision: selfPubRev
                            )
                        }
                    }
                    let writeError: Error?
                    let savedRev: BoundedFileReader.FileRevisionSnapshot?
                    switch writeResult {
                    case .success(let rev):
                        if customArchivedWriter == nil {
                            if let verifiedRev = Self.verifyPublishedReportRevision(at: url, expectedBytes: reportBytes, returnedRevision: rev) {
                                writeError = nil
                                savedRev = verifiedRev
                            } else {
                                writeError = DestinationPublicationError.destinationChanged
                                savedRev = nil
                            }
                        } else {
                            writeError = nil
                            savedRev = rev
                        }
                    case .failure(let err):
                        writeError = err
                        savedRev = nil
                    }
                    let ok = (writeError == nil)
                    let precomputedDigest = ok ? nil : FeedbackAttachmentClient.digest(reportBytes)
                    let precomputedBytes = ok ? nil : reportBytes.count
                    let recoveryToken = ok ? nil : self?.beginRecoveryPersistenceToken()
                    releaseQueue(ok ? .succeeded : .failed, savedRev)
                    Task { @MainActor [weak self] in
                        guard let self else { completion(false); return }
                        if ok {
                            // H19-02: Verify BOTH parent revisions AND per-incident material edit
                            // revision before either eviction branch so concurrent material edits
                            // during a slow write are NEVER discarded!
                            let oldestMaterialsStillUnchanged = FeedbackMaterialWindow.currentMaterialEditRevision(for: oldestID) == capturedMaterialEditRev
                            let oldestStillUnchangedInArchive = self.previousDrafts.contains { entry in
                                entry.id == oldestID
                                    && entry.notesEditRevision == oldestNotesRev
                                    && entry.diagnosticsEditRevision == oldestDiagRev
                                    && entry.diagnosticsContentRevision == oldestDiagContentRev
                            }
                            if !oldestMaterialsStillUnchanged {
                                self.setManagedStatusKey("Saved an earlier snapshot of the oldest draft. Newer material edits were kept.")
                                completion(false)
                                return
                            }
                            // H19-10: When selected local resource files exist, this Markdown export
                            // is text-only; keep the draft and selected resources intact until the
                            // user saves a reviewed ZIP or explicitly discards the draft!
                            if hadSelectedResources {
                                self.setManagedStatusKey("Saved text-only copy of the oldest draft. Selected local resources were retained until you save a ZIP or explicitly discard the draft.")
                                completion(false)
                                return
                            }
                            // H22-35, H31-02 & R40 F-01: When retained alternate material versions
                            // OR the archived draft itself hold user-edited diagnostic text or
                            // independent Keep Both notes omitted from the exported file, keep the
                            // oldest draft recoverable instead of silently discarding those edits!
                            if hadDistinctAlternateDiagnostics || oldestHasExcludedEditedDiagnostics {
                                self.setManagedStatusKey("Saved text-only copy of the oldest draft. Alternate diagnostic edits were retained until you review or explicitly discard the draft.")
                                completion(false)
                                return
                            }
                            if hadUncoveredIndependentNotes {
                                self.setManagedStatusKey("Saved text-only copy of the oldest draft. Alternate draft notes were retained until you review or explicitly discard the draft.")
                                completion(false)
                                return
                            }
                            if hadUncoveredRawSlots {
                                self.setManagedStatusKey("Saved an incomplete copy of the oldest draft. Uncovered reproduction material slots were retained until you review or explicitly discard the draft.")
                                completion(false)
                                return
                            }
                            let requestStillCurrent = (
                                self.archiveMutationGeneration == capturedArchiveGen
                                    && self.trackingIncident.id == activeID
                                    && self.notesEditRevision == activeNotesRev
                                    && self.diagnosticsEditRevision == activeDiagRev
                                    && self.userDiagnosticsEditRevision == activeUserDiagRev
                            )
                            if requestStillCurrent && oldestStillUnchangedInArchive && guardStillValid() {
                                let hadAnyEvictedState = hadIncludedMaterials || FeedbackMaterialWindow.hasAnyTrackedMaterialOrPreservedState(for: oldestID)
                                let committed = commit(true, oldestID)
                                if committed {
                                    if hadAnyEvictedState {
                                        self.scheduleEvictedMaterialCleanup(
                                            for: oldestID,
                                            label: oldestLabel,
                                            expectedExportedInventory: exportedInventory,
                                            evictedDraft: oldest,
                                            expectedMaterialEditRevision: capturedMaterialEditRev
                                        )
                                    }
                                    self.setManagedStatusKey(statusOnSavedAndCompleted)
                                }
                                completion(committed)
                            } else {
                                if oldestStillUnchangedInArchive {
                                    let hadAnyEvictedState = hadIncludedMaterials || FeedbackMaterialWindow.hasAnyTrackedMaterialOrPreservedState(for: oldestID)
                                    self.previousDrafts.removeAll { $0.id == oldestID }
                                    if hadAnyEvictedState {
                                        self.scheduleEvictedMaterialCleanup(
                                            for: oldestID,
                                            label: oldestLabel,
                                            expectedExportedInventory: exportedInventory,
                                            evictedDraft: oldest,
                                            expectedMaterialEditRevision: capturedMaterialEditRev
                                        )
                                    }
                                }
                                // Active draft or archive changed during slow save: keep user's newer
                                // draft/restored selection completely untouched! (H18-02)
                                self.setManagedStatusKey("Oldest draft saved.")
                                completion(false)
                            }
                        } else {
                            // Keep frozen oldest-draft snapshot recoverable with Save Elsewhere / Copy This Snapshot / Report (H18-14, H22-45, H24-20).
                            self.recordPreservedConflictIfNeeded(from: writeError, defaultFilename: defaultFilename)
                            self.setManagedStatusKey("Could not save the report. You can copy it instead.")
                            self.appendFailedReportSave(
                                FailedReportSave(
                                    id: UUID(),
                                    originIncidentID: oldestID,
                                    originNotesRevision: oldestNotesRev,
                                    originDiagnosticsRevision: oldestDiagRev,
                                    originDiagnosticsContentRevision: oldestDiagContentRev,
                                    originSaveRequestID: 0,
                                    snapshot: reportBody,
                                    snapshotDigestSHA256: precomputedDigest,
                                    snapshotByteSize: precomputedBytes,
                                    defaultFilename: defaultFilename,
                                    isArchivedOldestDraft: true,
                                    needsMaterialReassembly: false,
                                    lastRetryErrorKey: nil,
                                    error: writeError
                                ),
                                recoveryToken: recoveryToken,
                                onSpillSettled: { completion(false) }
                            )
                        }
                    }
                }
            }

            if oldestHasMaterials {
                // H18-03, H19-02, H19-03, H19-04, H19-10, H20-04, H20-05, H22-35, H26-03, H26-14:
                // Read bounded reproduction materials, carry exact exported inventory into cleanup,
                // mark read failures as unverifiable material baselines, and cancel the reserved
                // publication ticket on every early exit/read failure!
                let oldestNotes = oldest.notes
                let oldestIncludeDiagnostics = oldest.includeDiagnostics
                let oldestDiagnostics = oldest.diagnostics
                FeedbackMaterialWindow.readMaterialExportSupplementAsync(
                    for: oldestID,
                    parentNotes: oldestNotes,
                    parentNotesEditRevision: oldestNotesRev,
                    parentIncludeDiagnostics: oldestIncludeDiagnostics,
                    parentDiagnostics: oldestDiagnostics
                ) { [weak self] materialResult in
                    Task { @MainActor [weak self] in
                        guard let self else {
                            DestinationPublicationQueue.shared.cancelTicket(pubTicket, outcome: .cancelled)
                            completion(false)
                            return
                        }
                        switch materialResult {
                        case .success(let supplement):
                            let combinedBody = baseReportBody + (supplement.markdown ?? "")
                            // H-10: Trigger verified spill cleanup whenever a verified disk
                            // inventory exists (even for notes-only recovered drafts whose notes
                            // were already covered by `baseReportBody`, making `supplement.markdown == nil`),
                            // while preserving all resource, alternate-diagnostic, and revision guards!
                            let hasVerifiedSpillInventoryToClean = (supplement.markdown != nil)
                                || !supplement.exportedInventory.diskEntries.isEmpty
                            writeExportBody(
                                combinedBody,
                                hasVerifiedSpillInventoryToClean,
                                supplement.capturedMaterialEditRevision,
                                supplement.hasSelectedResources,
                                supplement.hasDistinctAlternateDiagnostics,
                                supplement.hasUncoveredIndependentNotes,
                                supplement.hasUncoveredRawSlots,
                                supplement.exportedInventory
                            )
                        case .failure(let readErr):
                            DestinationPublicationQueue.shared.cancelTicket(pubTicket, outcome: .failed)
                            self.setManagedStatusKey("Could not read reproduction materials for the oldest draft. You can still copy or save the report text alone, or try full recovery again.")
                            self.appendFailedReportSave(
                                FailedReportSave(
                                    id: UUID(),
                                    originIncidentID: oldestID,
                                    originNotesRevision: oldestNotesRev,
                                    originDiagnosticsRevision: oldestDiagRev,
                                    originDiagnosticsContentRevision: oldestDiagContentRev,
                                    originSaveRequestID: 0,
                                    snapshot: baseReportBody,
                                    defaultFilename: defaultFilename,
                                    isArchivedOldestDraft: true,
                                    needsMaterialReassembly: true,
                                    expectedMaterialEditRevision: initialMaterialEditRev,
                                    expectedPersistentMaterialVersionDigest: nil,
                                    unverifiableMaterialBaseline: true,
                                    parentNotesAtFailure: oldestNotes,
                                    parentIncludeDiagnosticsAtFailure: oldestIncludeDiagnostics,
                                    materialReadFailed: true,
                                    lastRetryErrorKey: "Could not read reproduction materials for the oldest draft. You can still copy or save the report text alone, or try full recovery again.",
                                    error: readErr
                                ),
                                onSpillSettled: { completion(false) }
                            )
                        }
                    }
                }
            } else {
                writeExportBody(baseReportBody, false, initialMaterialEditRev, oldestHasSelectedResources, false, false, false, nil)
            }
        }
    }

    /// Restores a previously archived draft (e.g. after clicking New Report) without losing current edits (H9-53).
    @discardableResult
    func restorePreviousDraft(_ id: UUID) -> Bool {
        guard !isDiscardingDraft else { return false }
        guard let idx = previousDrafts.firstIndex(where: { $0.id == id }) else { return false }
        let target = previousDrafts.remove(at: idx)
        archiveMutationGeneration &+= 1
        // H28-02 & H29-10: Restoring an archived draft transfers it back to live ownership,
        // invalidates any pending automatic archived cleanup action from an earlier export, AND
        // retires the matching cleanup marker so quit no longer warns about unsaved materials!
        archivedCleanupRetrySeqByIncident[id, default: 0] &+= 1
        let retiringTokens = (archivedMaterialCleanupFailures + dismissedArchivedCleanupFailures)
            .filter { $0.id == id }
            .compactMap(\.cleanupToken)
        let hadAnyCleanupRow = archivedMaterialCleanupFailures.contains { $0.id == id }
            || dismissedArchivedCleanupFailures.contains { $0.id == id }
        archivedMaterialCleanupFailures.removeAll { $0.id == id }
        dismissedArchivedCleanupFailures.removeAll { $0.id == id }
        if hadAnyCleanupRow {
            if retiringTokens.isEmpty {
                FeedbackMaterialWindow.acknowledgeCleanupFailureDismissed(for: id)
            } else {
                for tok in retiringTokens {
                    FeedbackMaterialWindow.acknowledgeCleanupFailureDismissed(for: id, matchingToken: tok)
                }
            }
        }
        if hasUnsavedEditableContent {
            let outgoingOrder = allocateArchiveOrder(preserving: currentDraftArchiveOrder)
            let outgoing = ArchivedDraft(
                incident: trackingIncident,
                notes: notes,
                diagnostics: diagnostics,
                includeDiagnostics: includeDiagnostics,
                notesEditRevision: notesEditRevision,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                userDiagnosticsEditRevision: userDiagnosticsEditRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                userEditedDiagnostics: userEditedDiagnostics,
                archivedAtOrder: outgoingOrder
            )
            // Append outgoing draft to the tail so repeated Restore clicks cycle through EVERY
            // archived draft while true archive age remains preserved in `archivedAtOrder` (H10-45, H18-02).
            previousDrafts.append(outgoing)
        }
        isRestoringOrResetting = true
        isApplyingGeneratedDiagnostics = true
        diagnosticRequestGeneration &+= 1
        trackingIncident = target.incident
        notes = target.notes
        diagnostics = target.diagnostics
        includeDiagnostics = target.includeDiagnostics
        notesEditRevision = target.notesEditRevision
        diagnosticsEditRevision = target.diagnosticsEditRevision
        diagnosticsContentRevision = target.diagnosticsContentRevision
        userDiagnosticsEditRevision = target.userDiagnosticsEditRevision
        explicitDiagnosticsChoice = target.explicitDiagnosticsChoice
        userEditedDiagnostics = target.userEditedDiagnostics
        currentDraftArchiveOrder = target.archivedAtOrder
        hasInitializedDiagnostics = !target.diagnostics.isEmpty || target.userEditedDiagnostics
        lastGeneratedDiagnostics = target.userEditedDiagnostics ? "" : target.diagnostics
        if let scopedFailure = discardFailuresByIncidentID[target.id] {
            includeDiscardFailureDiagnostics = scopedFailure.failureDraft.includeDiagnostics
        }
        // H23-17: Clear stale copy/browser recovery banner from the outgoing draft when restoring another draft!
        if operationActionFailure?.originIncidentID != target.id {
            operationActionFailure = nil
        }
        if isLoadingActiveRecoveredDraft {
            setManagedStatusKey("Restoring saved draft…")
        } else if let conflict = activeRecoveredDraftConflict {
            setManagedStatusKey(conflict.messageKey)
        } else if let loadFail = activeRecoveredDraftLoadFailure {
            setManagedStatusKey(loadFail.messageKey)
        } else if activeDismissedRecoveredDraftLoadFailure != nil {
            setManagedStatusKey("Previously saved draft was not loaded. The report shown may be incomplete. Retry loading or keep using this copy.")
        } else {
            setManagedStatusKey("Previous draft restored.")
        }
        isApplyingGeneratedDiagnostics = false
        isRestoringOrResetting = false
        // R41 F-15 & R46 Host F-06: Regenerate untouched diagnostics when cleared or when a
        // notes-only recovered draft finished restoring while archived, honoring opt-out and
        // deliberately edited empty text (never mutating non-recovered in-memory drafts).
        if target.needsDiagnosticsRegeneration
            && includeDiagnostics
            && !userEditedDiagnostics
            && diagnostics.isEmpty
            && !isLoadingActiveRecoveredDraft
            && activeRecoveredDraftConflict == nil
            && !hasUnresolvedRecoveredDraftLoadFailure {
            regenerateDiagnosticsIfNeededAfterRecovery(for: target.id)
        }
        return true
    }
}

@MainActor
final class FeedbackWindowController {
    static let shared = FeedbackWindowController()
    private var window: NSWindow?
    private var languageCancellable: AnyCancellable?

    /// Refreshes retained window title, localized draft status, and layout direction when UI language changes (H10-54, H12-25).
    func applyLocalizationToWindow() {
        GeneralFeedbackDraftStore.shared.refreshLocalizedStatus()
        guard let window else { return }
        window.title = feedbackText("Report an Issue")
        let lang = AppearancePreference.shared.cachedUILanguage
        window.contentView?.userInterfaceLayoutDirection = InterfaceLayoutDirection.appKit(for: lang)
    }

    /// Computes initial and minimum window sizes that always fit inside compact displays (e.g. 640pt height)
    /// while leaving the full form scrollable and primary actions reachable (H9-39).
    static func fittedWindowGeometry(forVisibleFrame visibleFrame: NSRect) -> (initialSize: NSSize, minSize: NSSize) {
        let maxW = max(480, floor(visibleFrame.width - 40))
        let maxH = max(360, floor(visibleFrame.height - 60))
        let minW = min(560, maxW)
        let minH = min(420, maxH)
        let initW = min(780, maxW)
        let initH = min(740, maxH)
        return (
            initialSize: NSSize(width: max(initW, minW), height: max(initH, minH)),
            minSize: NSSize(width: minW, height: minH)
        )
    }

    func show() {
        let shouldPresent = !FeedbackPanelStyle.isRunningUnderXCTest
        if let window {
            applyLocalizationToWindow()
            if shouldPresent {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
            return
        }
        let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let geometry = Self.fittedWindowGeometry(forVisibleFrame: visibleFrame)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: geometry.initialSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.minSize = geometry.minSize
        window.title = feedbackText("Report an Issue")
        window.contentView = NSHostingView(rootView: FeedbackView(
            draft: GeneralFeedbackDraftStore.shared,
            close: { [weak window] in window?.close() }
        ))
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        applyLocalizationToWindow()
        languageCancellable = AppearancePreference.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyLocalizationToWindow()
            }
        if shouldPresent {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// Exposed internally for testing retained window localization updates without showing modal windows (H10-54).
    var windowForTesting: NSWindow? { window }

    /// Presents shared `.browser` incident recovery when the feature-suggestion URL cannot open,
    /// without misclaiming a local report exists to copy or save, while offering Copy Link and
    /// one-click contextual problem reporting (H5-31).
    func showFeatureFallback(
        copyWriter: (String) -> Bool = { SafePasteboard.write($0) },
        presentAlert: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        reportIncident: (IncidentDraft) -> Void = { ErrorFeedback.report($0) }
    ) {
        let incident = ErrorFeedback.capture(.browser, useCachedPreferences: true)
        let draft = IncidentDraft(incident)
        let alert = NSAlert()
        alert.messageText = ErrorFeedback.text(incident.displayTitle)
        alert.informativeText = ErrorFeedback.text(incident.guidance)
        alert.accessoryView = IncidentFeedbackControls.makeFallbackAccessory(
            address: FeedbackIssueLink.feature.absoluteString,
            draft: draft
        )
        alert.addButton(withTitle: feedbackText("Copy Link"))
        alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
        alert.addButton(withTitle: feedbackText("Close"))
        let response = presentAlert(alert)
        if response == .alertFirstButtonReturn {
            if !copyWriter(FeedbackIssueLink.feature.absoluteString) {
                if draft.incident.steps.count < 12 {
                    draft.incident.steps.append(IncidentStep(kind: .copy, phase: .failed, date: Date()))
                }
                let retryAlert = NSAlert()
                retryAlert.messageText = ErrorFeedback.text(incident.displayTitle)
                retryAlert.informativeText = ErrorFeedback.text("Could not copy the link. Select it below to copy manually.")
                retryAlert.accessoryView = IncidentFeedbackControls.makeFallbackAccessory(
                    address: FeedbackIssueLink.feature.absoluteString,
                    draft: draft
                )
                retryAlert.addButton(withTitle: feedbackText("Close"))
                retryAlert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
                if presentAlert(retryAlert) == .alertSecondButtonReturn {
                    reportIncident(draft)
                }
            }
        } else if response == .alertSecondButtonReturn {
            reportIncident(draft)
        }
    }
}

struct FeedbackView: View {
    @ObservedObject var draft: GeneralFeedbackDraftStore
    @ObservedObject private var followUp = FeedbackFollowUpController.shared
    @ObservedObject private var preference = AppearancePreference.shared
    let close: () -> Void
    @State private var clearConfirmation = false

    @MainActor
    init(draft: GeneralFeedbackDraftStore? = nil, close: @escaping () -> Void) {
        self.draft = draft ?? .shared
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(feedbackText("Report an Issue")).font(.title2).bold()
                    Text(feedbackText("Review your report before continuing. The summary will be sent to GitHub; submitted issues are public."))
                        .font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Toggle(
                            feedbackText("Check my submitted Issues for replies"),
                            isOn: Binding(get: { followUp.followRepliesEnabled }, set: { followUp.enable($0) })
                        )
                        Spacer()
                        Button(feedbackText("My Feedback")) { followUp.show() }
                    }
                    HStack {
                        Button(feedbackText("Attach Reproduction Materials…")) {
                            FeedbackMaterialWindow.show(draft.makeMaterialDraft())
                        }
                        .disabled(draft.isDiscardingDraft)
                        if let prior = draft.previousDrafts.first {
                            Button(feedbackText("Restore Previous Draft")) {
                                _ = draft.restorePreviousDraft(prior.id)
                            }
                            .disabled(draft.isDiscardingDraft)
                        }
                    }
                    if draft.recoveredDraftsScanFailure != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText("Could not verify saved reproduction materials on disk. Previously found drafts were kept. Rescan or report this problem."))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: draft.recoveredDraftsScanFailure?.includeDiagnostics ?? true))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(
                                ErrorFeedback.text("Include diagnostics"),
                                isOn: Binding(
                                    get: { draft.recoveredDraftsScanFailure?.includeDiagnostics ?? true },
                                    set: {
                                        draft.recoveredDraftsScanFailure?.includeDiagnostics = $0
                                        draft.recoveredDraftsScanFailure?.failureDraft.includeDiagnostics = $0
                                    }
                                )
                            )
                            .font(.caption)
                            HStack(spacing: 8) {
                                Button(feedbackText("Rescan Saved Materials")) {
                                    draft.reconcileRecoveredUnsentMaterialDraftsOnLaunch(reconcileDiscardTransactions: true)
                                }
                                .controlSize(.small)
                                Button(ErrorFeedback.text("Report This Problem")) {
                                    draft.reportRecoveredDraftsScanFailure(review: false)
                                }
                                .controlSize(.small)
                                Button(ErrorFeedback.text("Review Feedback…")) {
                                    draft.reportRecoveredDraftsScanFailure(review: true)
                                }
                                .controlSize(.small)
                                Button(feedbackText("Dismiss")) {
                                    draft.dismissRecoveredDraftsScanFailure()
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    if !draft.recoveredUnsentDrafts.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText("Saved reproduction materials from an earlier session were found on disk."))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(draft.recoveredUnsentDrafts) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(String(item.incidentID.uuidString.prefix(8)))
                                            .font(.caption2.monospaced())
                                            .foregroundColor(.secondary)
                                        Button(feedbackText("Restore Saved Materials")) {
                                            draft.restoreRecoveredUnsentDraftWithEvictionCheck(item.incidentID)
                                        }
                                        .controlSize(.small)
                                        .disabled(draft.isDiscardingDraft || draft.discardingRecoveredDraftIDs.contains(item.incidentID))
                                        Button(feedbackText("Discard Saved Materials")) {
                                            draft.discardRecoveredUnsentDraft(item.incidentID)
                                        }
                                        .controlSize(.small)
                                        .disabled(draft.isDiscardingDraft || draft.discardingRecoveredDraftIDs.contains(item.incidentID) || !item.hasCompleteFileRevisions)
                                    }
                                    if let discardFailure = draft.recoveredDraftDiscardFailures[item.incidentID] {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(feedbackText(discardFailure.messageKey))
                                                .font(.caption2)
                                                .foregroundColor(.primary)
                                                .fixedSize(horizontal: false, vertical: true)
                                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: discardFailure.includeDiagnostics))
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                            Toggle(
                                                ErrorFeedback.text("Include diagnostics"),
                                                isOn: draft.recoveredDraftDiscardFailureDiagnosticsBinding(for: item.incidentID)
                                            )
                                            .font(.caption2)
                                            HStack(spacing: 8) {
                                                if discardFailure.requiresRescan {
                                                    Button(feedbackText("Rescan Saved Materials")) {
                                                        draft.rescanRecoveredUnsentDraftAfterDiscardFailure(item.incidentID)
                                                    }
                                                    .controlSize(.small)
                                                    .disabled(draft.isDiscardingDraft || draft.discardingRecoveredDraftIDs.contains(item.incidentID))
                                                } else {
                                                    Button(feedbackText("Try Again")) {
                                                        draft.discardRecoveredUnsentDraft(item.incidentID)
                                                    }
                                                    .controlSize(.small)
                                                    .disabled(draft.isDiscardingDraft || draft.discardingRecoveredDraftIDs.contains(item.incidentID))
                                                }
                                                Button(ErrorFeedback.text("Report This Problem")) {
                                                    draft.reportRecoveredDraftDiscardFailure(item.incidentID, review: false)
                                                }
                                                .controlSize(.small)
                                                Button(ErrorFeedback.text("Review Feedback…")) {
                                                    draft.reportRecoveredDraftDiscardFailure(item.incidentID, review: true)
                                                }
                                                .controlSize(.small)
                                                Button(feedbackText("Dismiss")) {
                                                    draft.dismissRecoveredDraftDiscardFailure(item.incidentID)
                                                }
                                                .controlSize(.small)
                                            }
                                        }
                                        .padding(6)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(Color(NSColor.textBackgroundColor)))
                                    }
                                }
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    Text(feedbackText("What happened? Include steps to reproduce and what you expected."))
                        .font(.headline)
                    TextEditor(text: $draft.notes)
                        .font(.system(size: 13)).frame(minHeight: 85, idealHeight: 95)
                        .disabled(draft.isDiscardingDraft)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(NSColor.separatorColor)))
                        .accessibilityLabel(feedbackText("Problem description"))
                    Toggle(feedbackText("Include diagnostics and recent settings changes"), isOn: $draft.includeDiagnostics)
                        .disabled(draft.isDiscardingDraft)
                    Text(feedbackText("Stored locally: the latest 200 settings changes, without time expiration. Document contents and file paths are excluded."))
                        .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    TextEditor(text: $draft.diagnostics)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(minHeight: 160, idealHeight: 220)
                        .disabled(!draft.includeDiagnostics || draft.isDiscardingDraft)
                        .opacity(draft.includeDiagnostics ? 1 : 0.5)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(NSColor.separatorColor)))
                        .accessibilityLabel(feedbackText("Diagnostic report"))
                    if !draft.localizedStatus.isEmpty {
                        Text(draft.localizedStatus).font(.caption).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let clearFailure = draft.settingsHistoryClearFailure {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText("Could not clear settings history on disk. Try again or check disk permissions."))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: draft.includeClearFailureDiagnostics))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(ErrorFeedback.text("Include diagnostics"), isOn: $draft.includeClearFailureDiagnostics)
                                .font(.caption)
                            HStack(spacing: 8) {
                                Button(feedbackText("Try Again")) {
                                    performClearSettingsHistory()
                                }
                                Button(ErrorFeedback.text("Report This Problem")) {
                                    clearFailure.includeDiagnostics = draft.includeClearFailureDiagnostics
                                    ErrorFeedback.report(clearFailure, failure: { ErrorFeedback.showDraft($0, failed: true) })
                                }
                                Button(ErrorFeedback.text("Review Feedback…")) {
                                    clearFailure.includeDiagnostics = draft.includeClearFailureDiagnostics
                                    ErrorFeedback.report(clearFailure, review: true, failure: { ErrorFeedback.showDraft($0, failed: true) })
                                }
                                Button(feedbackText("Dismiss")) {
                                    draft.dismissSettingsHistoryClearFailure()
                                }
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    if let failureOwnerID = draft.activeDiscardMaterialsFailureOwnerID {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText("Could not remove saved reproduction drafts from disk. Keep this report and try again."))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: draft.includeDiscardFailureDiagnostics))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(ErrorFeedback.text("Include diagnostics"), isOn: $draft.includeDiscardFailureDiagnostics)
                                .font(.caption)
                            HStack(spacing: 8) {
                                Button(feedbackText("Try Again")) {
                                    draft.retryDiscardMaterialsFailure(expectedOwnerID: failureOwnerID, followUp: followUp) { discarded in
                                        if discarded { refresh() }
                                    }
                                }
                                .disabled(draft.isDiscardingDraft)
                                Button(ErrorFeedback.text("Report This Problem")) {
                                    draft.reportDiscardMaterialsFailure(review: false)
                                }
                                Button(ErrorFeedback.text("Review Feedback…")) {
                                    draft.reportDiscardMaterialsFailure(review: true)
                                }
                                Button(feedbackText("Dismiss")) {
                                    draft.dismissDiscardMaterialsFailure()
                                }
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    ForEach($draft.archivedMaterialCleanupFailures) { $cleanupFailure in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText("Could not remove saved reproduction drafts from disk. Keep this report and try again."))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(cleanupFailure.label)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: cleanupFailure.includeDiagnostics))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(ErrorFeedback.text("Include diagnostics"), isOn: $cleanupFailure.includeDiagnostics)
                                .font(.caption)
                            HStack(spacing: 8) {
                                Button(feedbackText("Try Again")) {
                                    draft.retryArchivedMaterialCleanup(cleanupFailure.id)
                                }
                                Button(ErrorFeedback.text("Report This Problem")) {
                                    draft.reportArchivedMaterialCleanupFailure(cleanupFailure.id, review: false)
                                }
                                Button(ErrorFeedback.text("Review Feedback…")) {
                                    draft.reportArchivedMaterialCleanupFailure(cleanupFailure.id, review: true)
                                }
                                Button(feedbackText("Dismiss")) {
                                    draft.dismissArchivedMaterialCleanupFailure(cleanupFailure.id)
                                }
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    if !draft.dismissedArchivedCleanupFailures.isEmpty {
                        Button(String(format: feedbackText("Show %d Dismissed Cleanup Issues"), draft.dismissedArchivedCleanupFailures.count)) {
                            draft.revealDismissedArchivedCleanupFailures()
                        }
                        .controlSize(.small)
                    }
                    if let actionFailure = draft.visibleOperationActionFailure {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText(actionFailure.messageKey))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: actionFailure.includeDiagnostics))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(
                                ErrorFeedback.text("Include diagnostics"),
                                isOn: Binding(
                                    get: { draft.visibleOperationActionFailure?.includeDiagnostics ?? true },
                                    set: { draft.operationActionFailure?.includeDiagnostics = $0 }
                                )
                            )
                            .font(.caption)
                            HStack(spacing: 8) {
                                if actionFailure.kind == .browser, actionFailure.fallbackURL != nil {
                                    Button(feedbackText("Copy Link")) {
                                        _ = draft.copyOperationActionFailureLink()
                                    }
                                } else {
                                    Button(feedbackText("Save Snapshot…")) {
                                        let panel = NSSavePanel()
                                        panel.nameFieldStringValue = "FluxMarkdown-report.md"
                                        panel.allowedFileTypes = ["md"]
                                        guard panel.runModal() == .OK, let url = panel.url else { return }
                                        draft.saveOperationActionFailureSnapshot(to: url)
                                    }
                                }
                                Button(ErrorFeedback.text("Report This Problem")) {
                                    draft.reportOperationActionFailure(review: false)
                                }
                                Button(ErrorFeedback.text("Review Feedback…")) {
                                    draft.reportOperationActionFailure(review: true)
                                }
                                Button(feedbackText("Dismiss")) {
                                    draft.dismissOperationActionFailure()
                                }
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    if draft.hasIncompleteFailedSaveInventory {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText(
                                draft.failedSaveInventoryFailure?.messageKey
                                ?? "Some saved reports could not be read from disk, so this list may be incomplete. Existing report files were kept on disk; retry or reveal the folder to preserve them."
                            ))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: draft.failedSaveInventoryFailure?.includeDiagnostics ?? true))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(
                                ErrorFeedback.text("Include diagnostics"),
                                isOn: draft.failedSaveInventoryFailureDiagnosticsBinding()
                            )
                                .font(.caption)
                            HStack(spacing: 8) {
                                Button(feedbackText("Retry Loading Saved Reports")) {
                                    draft.reconcilePersistedFailedSavesOnLaunch()
                                }
                                Button(feedbackText("Reveal Saved Reports Folder")) {
                                    draft.revealFailedSavesFolder()
                                }
                                Button(ErrorFeedback.text("Report This Problem")) {
                                    draft.reportFailedSaveInventoryFailure(review: false)
                                }
                                Button(ErrorFeedback.text("Review Feedback…")) {
                                    draft.reportFailedSaveInventoryFailure(review: true)
                                }
                            }
                            .controlSize(.small)
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    if !draft.overflowFailedReportSaves.isEmpty {
                        Button(String(format: feedbackText("Show %d Older Unsaved Reports"), draft.nextOlderFailedReportSavesRevealCount)) {
                            draft.revealOlderFailedReportSaves(pageSize: GeneralFeedbackDraftStore.olderFailedReportSavesPageSize)
                        }
                        .controlSize(.small)
                    }
                    ForEach(draft.preservedConflictRecoveries) { conflict in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText(conflict.guidanceKey))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                Button(feedbackText(conflict.titleKey)) {
                                    draft.performPreservedConflictRecovery(conflict.id)
                                }
                                .disabled(conflict.isSaving)
                                Button(feedbackText("Dismiss")) {
                                    draft.dismissPreservedConflictRecovery(conflict.id)
                                }
                                .disabled(conflict.isSaving)
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    ForEach($draft.failedSpillCleanupFailures) { $spillCleanup in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText("Could not remove a saved report snapshot from disk. Keep this window open and try again."))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(spillCleanup.filename)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: spillCleanup.includeDiagnostics))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(ErrorFeedback.text("Include diagnostics"), isOn: $spillCleanup.includeDiagnostics)
                                .font(.caption)
                            HStack(spacing: 8) {
                                Button(feedbackText("Try Again")) {
                                    draft.retryFailedSpillCleanup(spillCleanup.id)
                                }
                                Button(ErrorFeedback.text("Report This Problem")) {
                                    draft.reportFailedSpillCleanupFailure(spillCleanup.id, review: false)
                                }
                                Button(ErrorFeedback.text("Review Feedback…")) {
                                    draft.reportFailedSpillCleanupFailure(spillCleanup.id, review: true)
                                }
                                Button(feedbackText("Dismiss")) {
                                    draft.dismissFailedSpillCleanupFailure(spillCleanup.id)
                                }
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    ForEach($draft.failedReportSaves) { $failedSave in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(failedSave.isArchivedOldestDraft
                                 ? feedbackText("Could not save the oldest draft. Save this snapshot elsewhere or copy it.")
                                 : feedbackText("Could not save a report snapshot. Save it elsewhere or copy that exact snapshot."))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(failedSave.ownerDisplayLabel)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if let retryErrKey = failedSave.lastRetryErrorKey {
                                Text(feedbackText(retryErrKey))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: failedSave.includeFailureDiagnostics))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(
                                ErrorFeedback.text("Include diagnostics"),
                                isOn: draft.failedReportSaveDiagnosticsBinding(for: failedSave.id)
                            )
                                .font(.caption)
                            HStack(spacing: 8) {
                                if failedSave.snapshotCorrupted {
                                    Button(feedbackText("Save Incomplete Copy…")) {
                                        let panel = NSSavePanel()
                                        panel.nameFieldStringValue = failedSave.defaultFilename
                                        panel.allowedFileTypes = ["md"]
                                        guard panel.runModal() == .OK, let url = panel.url else { return }
                                        draft.retrySaveFailedReportSnapshot(
                                            failedSave.id,
                                            to: url,
                                            allowCorruptedSalvage: true
                                        )
                                    }
                                    .disabled(draft.inFlightFailedSaveRetryIDs.contains(failedSave.id))
                                    Button(feedbackText("Copy Incomplete Copy")) {
                                        _ = draft.copyFailedReportSnapshot(
                                            failedSave.id,
                                            allowCorruptedSalvage: true
                                        )
                                    }
                                } else {
                                    let isFrozenTextOnlyFallback = failedSave.needsMaterialReassembly
                                        && failedSave.materialsDriftDetected
                                        && !draft.hasLiveParentReportSnapshot(for: failedSave.originIncidentID)
                                    Button(isFrozenTextOnlyFallback
                                           ? feedbackText("Save Frozen Text Only…")
                                           : (failedSave.materialsDriftDetected
                                              ? feedbackText("Save Current Version…")
                                              : feedbackText("Save Elsewhere…"))) {
                                        let panel = NSSavePanel()
                                        panel.nameFieldStringValue = failedSave.defaultFilename
                                        panel.allowedFileTypes = ["md"]
                                        guard panel.runModal() == .OK, let url = panel.url else { return }
                                        draft.retrySaveFailedReportSnapshot(
                                            failedSave.id,
                                            to: url,
                                            allowChangedMaterials: failedSave.materialsDriftDetected
                                        )
                                    }
                                    .disabled(draft.inFlightFailedSaveRetryIDs.contains(failedSave.id))
                                    Button(isFrozenTextOnlyFallback
                                           ? feedbackText("Copy Frozen Text Only")
                                           : (failedSave.materialsDriftDetected
                                              ? feedbackText("Copy Current Version")
                                              : feedbackText("Copy This Snapshot"))) {
                                        _ = draft.copyFailedReportSnapshot(
                                            failedSave.id,
                                            allowChangedMaterials: failedSave.materialsDriftDetected
                                        )
                                    }
                                }
                                // F-06: Offer linked saved-materials recovery independently of text
                                // integrity whenever reassembly is needed and no live parent owns it!
                                if draft.canRestoreLinkedMaterialsForFailedReportSave(failedSave.id) {
                                    Button(feedbackText("Restore Saved Materials")) {
                                        _ = draft.restoreLinkedMaterialsForFailedReportSave(failedSave.id)
                                    }
                                    .disabled(draft.isDiscardingDraft)
                                }
                                if GeneralFeedbackDraftStore.shouldOfferReportOnlyRecoveryActions(for: failedSave) {
                                    Button(feedbackText("Save Report Only…")) {
                                        let panel = NSSavePanel()
                                        panel.nameFieldStringValue = failedSave.defaultFilename
                                        panel.allowedFileTypes = ["md"]
                                        guard panel.runModal() == .OK, let url = panel.url else { return }
                                        draft.retrySaveFailedReportSnapshot(
                                            failedSave.id,
                                            to: url,
                                            reportOnly: true
                                        )
                                    }
                                    Button(feedbackText("Copy Report Only")) {
                                        _ = draft.copyFailedReportSnapshot(
                                            failedSave.id,
                                            reportOnly: true
                                        )
                                    }
                                }
                                Button(ErrorFeedback.text("Report This Problem")) {
                                    draft.reportFailedReportSave(failedSave.id, review: false)
                                }
                                Button(ErrorFeedback.text("Review Feedback…")) {
                                    draft.reportFailedReportSave(failedSave.id, review: true)
                                }
                                Button(feedbackText("Dismiss")) {
                                    draft.dismissFailedReportSave(failedSave.id)
                                }
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    if draft.isLoadingActiveRecoveredDraft {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(feedbackText("Restoring saved draft…"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    } else if let conflict = draft.activeRecoveredDraftConflict {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText(conflict.messageKey))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                Button(feedbackText("Resolve Drafts…")) {
                                    draft.resolveRecoveredDraftConflict()
                                }
                                .controlSize(.small)
                                .disabled(draft.isDiscardingDraft)
                                if conflict.hasDamagedSibling {
                                    Button(feedbackText("Try Again")) {
                                        draft.retryLoadingRecoveredDraft()
                                    }
                                    .controlSize(.small)
                                    .disabled(draft.isDiscardingDraft)
                                }
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    } else if let loadFailure = draft.activeRecoveredDraftLoadFailure {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText(loadFailure.messageKey))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(ErrorFeedback.alertDisclosure(includeDiagnostics: loadFailure.includeDiagnostics))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(
                                ErrorFeedback.text("Include diagnostics"),
                                isOn: Binding(
                                    get: { draft.activeRecoveredDraftLoadFailure?.includeDiagnostics ?? true },
                                    set: {
                                        draft.setRecoveredDraftLoadFailureIncludeDiagnostics($0)
                                    }
                                )
                            )
                            .font(.caption)
                            HStack(spacing: 8) {
                                if loadFailure.isMissingDraft {
                                    Button(feedbackText("Rescan Saved Drafts")) {
                                        draft.rescanMissingRecoveredDraft()
                                    }
                                    .controlSize(.small)
                                } else {
                                    Button(feedbackText("Try Again")) {
                                        draft.retryLoadingRecoveredDraft()
                                    }
                                    .controlSize(.small)
                                }
                                Button(ErrorFeedback.text("Report This Problem")) {
                                    draft.reportRecoveredDraftLoadFailure(review: false)
                                }
                                .controlSize(.small)
                                Button(ErrorFeedback.text("Review Feedback…")) {
                                    draft.reportRecoveredDraftLoadFailure(review: true)
                                }
                                .controlSize(.small)
                                Button(feedbackText("Dismiss")) {
                                    draft.dismissRecoveredDraftLoadFailure()
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    } else if let dismissedFailure = draft.activeDismissedRecoveredDraftLoadFailure {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText("Previously saved draft was not loaded. The report shown may be incomplete. Retry loading or keep using this copy."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                if dismissedFailure.isMissingDraft {
                                    Button(feedbackText("Rescan Saved Drafts")) {
                                        draft.rescanMissingRecoveredDraft()
                                    }
                                    .controlSize(.small)
                                } else {
                                    Button(feedbackText("Try Again")) {
                                        draft.retryLoadingRecoveredDraft()
                                    }
                                    .controlSize(.small)
                                }
                                Button(feedbackText("Use Current Version Only")) {
                                    draft.acceptCurrentDraftWithoutRecoveredDiskCopy()
                                }
                                .controlSize(.small)
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(NSColor.controlBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(NSColor.separatorColor), lineWidth: 1))
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Button(feedbackText("Clear Settings History…")) { clearConfirmation = true }
                                .disabled(draft.isDiscardingDraft)
                            Button(feedbackText("Reset Diagnostics")) {
                                refresh()
                            }
                            .disabled(draft.isDiscardingDraft)
                            Button(feedbackText("New Report")) {
                                confirmAndStartNewReport()
                            }
                            .disabled(draft.isDiscardingDraft)
                            Button(feedbackText("Discard Draft")) {
                                draft.discardCurrentDraft(followUp: followUp) { discarded in
                                    if discarded {
                                        refresh()
                                    }
                                }
                            }
                            .disabled(draft.isDiscardingDraft)
                        }
                        HStack(spacing: 8) {
                            Button(feedbackText("Copy Report")) {
                                _ = draft.copyReport()
                            }
                            .disabled(draft.isDiscardingDraft || draft.isLoadingActiveRecoveredDraft || draft.isAwaitingRecoveredDraftChoice)
                            Button(
                                feedbackText(draft.hasUnresolvedRecoveredDraftLoadFailure ? "Save Incomplete Copy…" : "Save Report…"),
                                action: save
                            )
                                .disabled(draft.isDiscardingDraft || draft.isLoadingActiveRecoveredDraft || draft.isAwaitingRecoveredDraftChoice)
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Text(feedbackText("You submit the issue on GitHub. A GitHub account is required."))
                    .font(.caption).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(feedbackText("Cancel"), action: close)
                Button(feedbackText("Continue on GitHub…"), action: continueOnGitHub)
                    .disabled(draft.isDiscardingDraft || draft.isLoadingActiveRecoveredDraft || draft.isAwaitingRecoveredDraftChoice)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 480, minHeight: 360)
        .onAppear(perform: refreshIfNeeded)
        .alert(isPresented: $clearConfirmation) {
            Alert(title: Text(feedbackText("Clear Settings History?")),
                  message: Text(feedbackText("This removes recorded changes and startup snapshots. Your current settings stay unchanged.")),
                  primaryButton: .destructive(Text(feedbackText("Clear"))) {
                      performClearSettingsHistory()
                  }, secondaryButton: .cancel(Text(feedbackText("Cancel"))))
        }
        .interfaceLayoutDirection(for: preference.cachedUILanguage)
    }

    private func performClearSettingsHistory() {
        let preference = AppearancePreference.shared
        let capturedID = draft.trackingIncident.id
        let capturedUserDiagRev = draft.userDiagnosticsEditRevision
        let reqID = draft.beginClearSettingsHistoryRequest()
        if let history = preference.history {
            history.clearAsync(settings: preference.cachedDiagnosticSettings) { cleared in
                Task { @MainActor in
                    draft.applyClearSettingsHistoryResult(
                        cleared: cleared,
                        expectingIncidentID: capturedID,
                        requestID: reqID,
                        expectingUserDiagnosticsEditRevision: capturedUserDiagRev,
                        regenerate: refresh
                    )
                }
            }
        } else {
            draft.applyClearSettingsHistoryResult(
                cleared: false,
                expectingIncidentID: capturedID,
                requestID: reqID,
                expectingUserDiagnosticsEditRevision: capturedUserDiagRev,
                regenerate: refresh
            )
        }
    }

    private func confirmAndStartNewReport() {
        guard !draft.isDiscardingDraft else { return }
        guard draft.hasUnsavedEditableContent else {
            draft.startNewReport(preserveCurrent: false)
            refresh()
            return
        }
        // R42 Host F-14, R46 Host F-02, R60 H-F09 & R61 H-F10: While an earlier saved draft is
        // conflicted, failed to load (even if its alert banner was dismissed), or still loading
        // from disk, never offer silent Save-and-New; select the exact localized guidance and
        // recovery action for the state (offering Resolve Drafts… for conflicts alongside a safe
        // Start New Report that keeps both versions recoverable).
        if let spec = draft.incompleteRecoveryNewReportAlertSpec() {
            let alert = NSAlert()
            alert.messageText = feedbackText(spec.titleKey)
            alert.informativeText = feedbackText(spec.messageKey)
            for buttonKey in spec.buttonTitleKeys {
                alert.addButton(withTitle: feedbackText(buttonKey))
            }
            let response = alert.runModal()
            switch spec.kind {
            case .conflict:
                if response == .alertFirstButtonReturn {
                    draft.resolveRecoveredDraftConflict()
                } else if response == .alertSecondButtonReturn {
                    draft.startNewReportWithEvictionCheck(preserveCurrent: true) { started in
                        if started { refresh() }
                    }
                }
            case .loadFailure, .loading:
                if response == .alertFirstButtonReturn {
                    draft.startNewReportWithEvictionCheck(preserveCurrent: true) { started in
                        if started { refresh() }
                    }
                }
            }
            return
        }
        let alert = NSAlert()
        alert.messageText = feedbackText("Start a new report?")
        alert.informativeText = feedbackText("Your current report has unsaved edits. Save a copy first, or start a new report while keeping your previous draft recoverable.")
        alert.addButton(withTitle: feedbackText("Save Report…"))
        alert.addButton(withTitle: feedbackText("Start New Report"))
        alert.addButton(withTitle: feedbackText("Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "FluxMarkdown-report.md"
            panel.allowedFileTypes = ["md"]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            draft.saveReportAsyncDetailed(to: url) { ok, draftUnchanged in
                // Only reset the active draft if the user neither switched drafts nor edited
                // the report while saving to a slow destination (H10-44), and check eviction cap (H17-17).
                if ok && draftUnchanged {
                    draft.startNewReportWithEvictionCheck(preserveCurrent: true) { started in
                        if started { refresh() }
                    }
                }
            }
        case .alertSecondButtonReturn:
            draft.startNewReportWithEvictionCheck(preserveCurrent: true) { started in
                if started { refresh() }
            }
        default:
            break
        }
    }

    private func refreshIfNeeded() {
        // Only auto-populate on initial open, preserving an explicit empty edit across reopen (H8-26).
        if !draft.hasInitializedDiagnostics { refresh() }
    }

    private func refresh() {
        Self.refreshDraftDiagnosticsNonBlocking(
            draft: draft,
            preference: AppearancePreference.shared,
            fileURL: NSDocumentController.shared.currentDocument?.fileURL
        )
    }

    /// Populates diagnostics immediately from cached in-memory preferences and cached update
    /// history (ZERO synchronous disk/defaults reads on main), refreshes shared preferences,
    /// update history, and Quick Look diagnostics asynchronously off-main, and guards every late
    /// update against user edits or draft switches (H8-21, H9-38, R41 F-10, R62 H-F07).
    @MainActor
    static func refreshDraftDiagnosticsNonBlocking(
        draft: GeneralFeedbackDraftStore,
        preference: AppearancePreference,
        fileURL: URL? = nil,
        updateDiagnostics: UpdateDiagnostics = .shared,
        quickLookSummaryProvider: @escaping @Sendable (URL?) -> String = { QuickLookRegistration.diagnosticSummary(fileURL: $0) }
    ) {
        preference.flushSharedPreferencesAsync { _ in }
        var latestSettings = preference.cachedDiagnosticSettings
        var latestLanguage = preference.cachedUILanguage
        var latestEnvironment = DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: latestLanguage)
        var latestUpdateSummary = updateDiagnostics.cachedSummary()
        func buildBase(
            settings: [String: Any],
            language: String,
            environment: [String: String],
            updateSummary: String
        ) -> String {
            var history = preference.history?.snapshot() ?? SettingsHistorySnapshot()
            if preference.history == nil { history.warning = "history-unavailable-or-incomplete" }
            var mergedEnv = environment
            mergedEnv["languagePreference"] = language
            return FeedbackReport.markdown(
                settings: settings,
                environment: mergedEnv,
                history: history
            ) + updateSummary
        }
        var currentBase = buildBase(
            settings: latestSettings,
            language: latestLanguage,
            environment: latestEnvironment,
            updateSummary: latestUpdateSummary
        )
        var latestQLSummary: String? = nil
        let requestToken = draft.applyGeneratedDiagnostics(currentBase)
        DiagnosticEnvironment.refreshAsync(languagePreference: latestLanguage) { refreshedEnv in
            Task { @MainActor in
                latestEnvironment = refreshedEnv
                let nextBase = buildBase(
                    settings: latestSettings,
                    language: latestLanguage,
                    environment: latestEnvironment,
                    updateSummary: latestUpdateSummary
                )
                currentBase = nextBase
                let combined = nextBase + (latestQLSummary ?? "")
                draft.replaceAsyncGeneratedDiagnosticsIfUnedited(
                    combined,
                    expectingIncidentID: requestToken.incidentID,
                    generation: requestToken.generation
                )
            }
        }
        updateDiagnostics.refreshSummaryAsync { refreshedUpdate in
            Task { @MainActor in
                guard refreshedUpdate != latestUpdateSummary else { return }
                latestUpdateSummary = refreshedUpdate
                let nextBase = buildBase(
                    settings: latestSettings,
                    language: latestLanguage,
                    environment: latestEnvironment,
                    updateSummary: latestUpdateSummary
                )
                currentBase = nextBase
                let combined = nextBase + (latestQLSummary ?? "")
                draft.replaceAsyncGeneratedDiagnosticsIfUnedited(
                    combined,
                    expectingIncidentID: requestToken.incidentID,
                    generation: requestToken.generation
                )
            }
        }
        _ = preference.observePreferenceChangesNonBlockingWithRevision { refreshedSnap, _ in
            Task { @MainActor in
                latestSettings = AppearancePreference.diagnosticSettings(from: refreshedSnap)
                latestLanguage = AppearancePreference.validatedUILanguage(refreshedSnap["uiLanguage"] as? String)
                let nextBase = buildBase(
                    settings: latestSettings,
                    language: latestLanguage,
                    environment: latestEnvironment,
                    updateSummary: latestUpdateSummary
                )
                currentBase = nextBase
                let combined = nextBase + (latestQLSummary ?? "")
                draft.replaceAsyncGeneratedDiagnosticsIfUnedited(
                    combined,
                    expectingIncidentID: requestToken.incidentID,
                    generation: requestToken.generation
                )
            }
        }
        DispatchQueue.global(qos: .utility).async {
            let summary = quickLookSummaryProvider(fileURL)
            DispatchQueue.main.async {
                latestQLSummary = summary
                draft.appendAsyncDiagnosticsIfUnedited(
                    summary,
                    expectingBase: currentBase,
                    incidentID: requestToken.incidentID,
                    generation: requestToken.generation
                )
            }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "FluxMarkdown-report.md"
        panel.allowedFileTypes = ["md"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        draft.saveReportAsync(
            to: url,
            allowIncompleteWhileLoading: draft.hasUnresolvedRecoveredDraftLoadFailure
        )
    }

    private func continueOnGitHub() {
        _ = draft.openGitHubReport(followUp: followUp)
    }
}
