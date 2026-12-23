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
        let explicitDiagnosticsChoice: Bool
        let userEditedDiagnostics: Bool

        var fullReport: String {
            let header = "Incident: \(incident.id.uuidString)\n"
            return header + notes + (includeDiagnostics ? "\n\n" + diagnostics : "")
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
                notifyOpenMaterialsWindow()
            }
        }
    }
    @Published var trackingIncident: ErrorIncident
    @Published var notes = "" {
        didSet {
            if !isRestoringOrResetting && oldValue != notes {
                notesEditRevision = ErrorFeedback.nextEditRevision(for: trackingIncident.id)
                notifyOpenMaterialsWindow()
            }
        }
    }
    @Published var diagnostics = "" {
        didSet {
            if !isRestoringOrResetting && oldValue != diagnostics {
                if !isApplyingGeneratedDiagnostics && hasInitializedDiagnostics {
                    userEditedDiagnostics = true
                    diagnosticsContentRevision = ErrorFeedback.nextEditRevision(for: trackingIncident.id)
                    notifyOpenMaterialsWindow()
                }
            }
        }
    }
    @Published var status = ""
    @Published private(set) var statusKey: String? = nil
    @Published private(set) var settingsHistoryClearFailure: IncidentDraft? = nil
    @Published var includeClearFailureDiagnostics = true {
        didSet {
            settingsHistoryClearFailure?.includeDiagnostics = includeClearFailureDiagnostics
        }
    }
    /// Tracks active asynchronous `Discard Draft` cleanup so editors/actions cannot mutate or
    /// archive the outgoing draft while spill removal is in flight (H17-03), and retains a frozen
    /// contextual failure draft with Retry / Report / Review / Dismiss when removal fails (H17-44).
    @Published private(set) var isDiscardingDraft = false
    @Published private(set) var discardMaterialsFailure: IncidentDraft? = nil
    @Published var includeDiscardFailureDiagnostics = true {
        didSet {
            discardMaterialsFailure?.includeDiagnostics = includeDiscardFailureDiagnostics
        }
    }
    @Published private(set) var hasInitializedDiagnostics = false
    @Published private(set) var previousDrafts: [ArchivedDraft] = []
    private var userEditedDiagnostics = false
    private var isApplyingGeneratedDiagnostics = false
    private var languageCancellable: AnyCancellable?
    var notesEditRevision: UInt64 = 0
    var diagnosticsEditRevision: UInt64 = 0
    var diagnosticsContentRevision: UInt64 = 0
    var explicitDiagnosticsChoice = false
    private var latestSaveRequestID: UInt64 = 0
    private(set) var diagnosticRequestGeneration: UInt64 = 0
    /// Tracks the last auto-generated diagnostic snapshot so Clear Settings History and late async
    /// Quick Look checks never overwrite manual edits—including deleting all text to `""` (H7-15, H8-26).
    var lastGeneratedDiagnostics = ""

    init(languagePreferenceProvider: @escaping () -> String? = { AppearancePreference.shared.uiLanguage }) {
        self.languagePreferenceProvider = languagePreferenceProvider
        // Use in-memory language preference so opening or resetting general feedback never reads
        // the preference file synchronously on the main thread (H9-38).
        self.trackingIncident = ErrorIncident(
            kind: .general,
            source: .app,
            phase: .started,
            environment: DiagnosticEnvironment.current(languagePreference: languagePreferenceProvider())
        )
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
        discardMaterialsFailure = nil
        if statusKey == "Could not remove saved reproduction drafts from disk. Keep this report and try again." {
            setManagedStatusKey(nil)
        }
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

    var hasUserEditedDiagnostics: Bool {
        userEditedDiagnostics
    }

    var hasUnsavedEditableContent: Bool {
        !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || userEditedDiagnostics
            || FeedbackMaterialWindow.hasUserEditedMaterials(for: trackingIncident.id)
    }

    /// Injectable hooks for testing coordinated parent Discard Draft, failure reporting, and
    /// 11th-draft eviction prompts (H16-18, H17-03, H17-17, H17-44).
    var confirmDiscardUnresolvedMaterialsForTesting: ((UUID) -> Bool)?
    var onDiscardMaterialsFailedForTesting: ((Error) -> Void)?
    var discardFailureReportHandlerForTesting: ((IncidentDraft, Bool) -> Void)?
    var confirmOldestDraftEvictionForTesting: ((ArchivedDraft) -> DraftEvictionChoice)?
    var saveArchivedDraftDestinationProviderForTesting: ((ArchivedDraft) -> URL?)?
    var archivedDraftWriterForTesting: ((String, URL) throws -> Void)?

    /// Discards the active draft together with any open or archived local reproduction materials
    /// for its incident UUID, locking edits and binding completion to the confirmed revisions so
    /// post-click edits can never be wiped, and capturing a frozen contextual failure draft with
    /// Retry / Report / Review / Dismiss when removal fails (H16-18, H17-03, H17-44).
    func discardCurrentDraft(
        followUp: FeedbackFollowUpController? = nil,
        onFinished: @escaping (Bool) -> Void
    ) {
        guard !isDiscardingDraft else {
            onFinished(false)
            return
        }
        let resolvedFollowUp = followUp ?? .shared
        let oldID = trackingIncident.id
        let capturedNotesRev = notesEditRevision
        let capturedDiagRev = diagnosticsEditRevision
        let capturedDiagContentRev = diagnosticsContentRevision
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
        discardMaterialsFailure = nil
        FeedbackMaterialWindow.discardArchivedMaterials(for: oldID) { [weak self] removed, error in
            Task { @MainActor [weak self] in
                guard let self else {
                    onFinished(false)
                    return
                }
                self.isDiscardingDraft = false
                guard removed else {
                    let incident = ErrorFeedback.capture(.fileRead, error: error, reason: .operationFailed, stage: "material-discard")
                    let failureDraft = IncidentDraft(incident)
                    failureDraft.includeDocument = false
                    failureDraft.materialContext = nil
                    failureDraft.includeDiagnostics = self.includeDiscardFailureDiagnostics
                    self.discardMaterialsFailure = failureDraft
                    let key = "Could not remove saved reproduction drafts from disk. Keep this report and try again."
                    self.setManagedStatusKey(key)
                    if let error { self.onDiscardMaterialsFailedForTesting?(error) }
                    onFinished(false)
                    return
                }
                self.discardMaterialsFailure = nil
                if self.trackingIncident.id == oldID {
                    let unchangedSinceClick = (
                        self.notesEditRevision == capturedNotesRev
                            && self.diagnosticsEditRevision == capturedDiagRev
                            && self.diagnosticsContentRevision == capturedDiagContentRev
                    )
                    resolvedFollowUp.untrack(oldID)
                    if unchangedSinceClick {
                        self.reset()
                        onFinished(true)
                    } else {
                        // Defense-in-depth (H17-03): if edits arrived while cleanup waited, preserve
                        // them under a fresh incident UUID instead of wiping newer user input!
                        self.isRestoringOrResetting = true
                        self.trackingIncident = ErrorIncident(
                            kind: .general,
                            source: .app,
                            phase: .started,
                            environment: DiagnosticEnvironment.current(languagePreference: self.languagePreferenceProvider())
                        )
                        self.isRestoringOrResetting = false
                        onFinished(false)
                    }
                    return
                }
                onFinished(true)
            }
        }
    }

    @discardableResult
    func applyGeneratedDiagnostics(_ generated: String) -> (incidentID: UUID, generation: UInt64) {
        let changed = (diagnostics != generated) || userEditedDiagnostics || !hasInitializedDiagnostics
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
            notifyOpenMaterialsWindow()
        }
        return (trackingIncident.id, diagnosticRequestGeneration)
    }

    /// Appends late async Quick Look diagnostic summary only if incident ID, request generation,
    /// user-edit flag, and base text all match (H8-26, H9-49).
    func appendAsyncDiagnosticsIfUnedited(
        _ summary: String,
        expectingBase expectedBase: String,
        incidentID: UUID? = nil,
        generation: UInt64? = nil
    ) {
        if let incidentID, trackingIncident.id != incidentID { return }
        if let generation, diagnosticRequestGeneration != generation { return }
        guard !userEditedDiagnostics, hasInitializedDiagnostics, diagnostics == expectedBase else { return }
        let updated = expectedBase + summary
        guard updated != diagnostics else { return }
        isApplyingGeneratedDiagnostics = true
        lastGeneratedDiagnostics = updated
        diagnostics = updated
        isApplyingGeneratedDiagnostics = false
        diagnosticsContentRevision = ErrorFeedback.nextEditRevision(for: trackingIncident.id)
        notifyOpenMaterialsWindow()
    }

    /// Applies the outcome of Clear Settings History without overwriting user-edited diagnostic notes (H7-15).
    /// On failure, freezes a separate `history-clear` incident so the user can report the clear error
    /// independently without touching their editable general draft (H12-27).
    func applyClearSettingsHistoryResult(cleared: Bool, expectingIncidentID: UUID? = nil, regenerate: () -> Void) {
        if let expectingIncidentID, trackingIncident.id != expectingIncidentID { return }
        if !cleared {
            let incident = ErrorFeedback.capture(.general, reason: .operationFailed, stage: "history-clear")
            let failureDraft = IncidentDraft(incident)
            failureDraft.includeDiagnostics = includeClearFailureDiagnostics
            settingsHistoryClearFailure = failureDraft
            setManagedStatusKey("Could not clear settings history on disk. Try again or check disk permissions.")
            return
        }
        settingsHistoryClearFailure = nil
        if hasUserEditedDiagnostics {
            setManagedStatusKey("Settings history cleared. Your edited diagnostic text was preserved.")
        } else {
            regenerate()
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
        return incidentDraft
    }

    func copyReport(using writer: (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }) -> Bool {
        if writer(fullReport) {
            setManagedStatusKey("Report copied.")
            return true
        } else {
            setManagedStatusKey("Could not copy the report. Select the text or save it instead.")
            return false
        }
    }

    /// Snapshots user input on `@MainActor` and writes the report on a background queue, updating
    /// `status` only if the originating draft is still active (H9-38). Also reports whether the
    /// active draft remained unchanged (same incident ID and edit revisions) so Save-and-New-Report
    /// never resets a draft the user edited or switched to while saving (H10-44).
    func saveReportAsync(
        to url: URL,
        writer: @escaping (String, URL) throws -> Void = { content, dest in
            try content.write(to: dest, atomically: true, encoding: .utf8)
        },
        completion: ((Bool) -> Void)? = nil
    ) {
        saveReportAsyncDetailed(to: url, writer: writer) { ok, _ in
            completion?(ok)
        }
    }

    func saveReportAsyncDetailed(
        to url: URL,
        writer: @escaping (String, URL) throws -> Void = { content, dest in
            try content.write(to: dest, atomically: true, encoding: .utf8)
        },
        completion: ((Bool, Bool) -> Void)? = nil
    ) {
        let snapshot = fullReport
        let capturedIncidentID = trackingIncident.id
        let capturedNotesRev = notesEditRevision
        let capturedDiagRev = diagnosticsEditRevision
        let capturedDiagContentRev = diagnosticsContentRevision
        latestSaveRequestID &+= 1
        let saveReqID = latestSaveRequestID
        // Serialize report saves per destination in confirmation order so an earlier slow save A
        // can never replace a newer confirmed save B or overwrite current success status (H11-16).
        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithOutcome(to: url) { [weak self] isSuperseded, releaseQueue in
            if isSuperseded() {
                releaseQueue(.superseded)
                Task { @MainActor in
                    completion?(false, false)
                }
                return
            }
            let ok: Bool
            do {
                try writer(snapshot, url)
                ok = true
            } catch {
                ok = false
            }
            releaseQueue(ok ? .succeeded : .failed)
            Task { @MainActor [weak self] in
                var draftUnchanged = false
                if let self, self.trackingIncident.id == capturedIncidentID {
                    draftUnchanged = (
                        self.notesEditRevision == capturedNotesRev &&
                        self.diagnosticsEditRevision == capturedDiagRev &&
                        self.diagnosticsContentRevision == capturedDiagContentRev
                    )
                    if self.latestSaveRequestID == saveReqID {
                        if ok {
                            self.setManagedStatusKey(
                                draftUnchanged
                                    ? "Report saved."
                                    : "Saved an earlier snapshot of your report. Save again to include your latest edits."
                            )
                        } else {
                            self.setManagedStatusKey("Could not save the report. You can copy it instead.")
                        }
                    }
                }
                completion?(ok, draftUnchanged)
            }
        }
    }

    func reset() {
        isRestoringOrResetting = true
        isApplyingGeneratedDiagnostics = true
        diagnosticRequestGeneration &+= 1
        includeDiagnostics = true
        trackingIncident = ErrorIncident(
            kind: .general,
            source: .app,
            phase: .started,
            environment: DiagnosticEnvironment.current(languagePreference: languagePreferenceProvider())
        )
        notes = ""
        diagnostics = ""
        lastGeneratedDiagnostics = ""
        setManagedStatusKey(nil)
        settingsHistoryClearFailure = nil
        discardMaterialsFailure = nil
        hasInitializedDiagnostics = false
        userEditedDiagnostics = false
        notesEditRevision = 0
        diagnosticsEditRevision = 0
        diagnosticsContentRevision = 0
        explicitDiagnosticsChoice = false
        isApplyingGeneratedDiagnostics = false
        isRestoringOrResetting = false
    }

    /// Returns the oldest archived draft that would exceed the 10-draft archive cap if the
    /// current unsaved draft is archived (H17-17).
    var oldestEvictableDraftIfStartingNewReport: ArchivedDraft? {
        guard hasUnsavedEditableContent else { return nil }
        let remainingAfterDedup = previousDrafts.filter { $0.id != trackingIncident.id }
        guard remainingAfterDedup.count >= Self.maxPreviousDraftCount else { return nil }
        return remainingAfterDedup.last
    }

    /// Starts a fresh independent general report with a new incident UUID without untracking
    /// a previously opened pending report in `My Feedback` (H8-19). Never silently drops the oldest
    /// unsaved draft at the 10-draft boundary unless eviction was explicitly confirmed (H9-53, H17-17).
    func startNewReport(preserveCurrent: Bool = true, allowEvictingOldest: Bool = false) {
        guard !isDiscardingDraft else { return }
        if preserveCurrent && hasUnsavedEditableContent {
            let archived = ArchivedDraft(
                incident: trackingIncident,
                notes: notes,
                diagnostics: diagnostics,
                includeDiagnostics: includeDiagnostics,
                notesEditRevision: notesEditRevision,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                userEditedDiagnostics: userEditedDiagnostics
            )
            previousDrafts.removeAll { $0.id == archived.id }
            previousDrafts.insert(archived, at: 0)
            if allowEvictingOldest && previousDrafts.count > Self.maxPreviousDraftCount {
                previousDrafts.removeLast(previousDrafts.count - Self.maxPreviousDraftCount)
            }
        }
        reset()
    }

    /// Starts a new report while checking the 10-draft archive cap: if archiving the current
    /// unsaved draft would exceed 10 entries, offers to save a copy of or explicitly discard the
    /// oldest unsaved draft before rotating (keeping all 10 + current intact on Cancel) (H17-17).
    func startNewReportWithEvictionCheck(preserveCurrent: Bool = true, completion: @escaping (Bool) -> Void) {
        guard !isDiscardingDraft else {
            completion(false)
            return
        }
        guard preserveCurrent, let oldest = oldestEvictableDraftIfStartingNewReport else {
            startNewReport(preserveCurrent: preserveCurrent, allowEvictingOldest: false)
            completion(true)
            return
        }
        let choice: DraftEvictionChoice
        if let hook = confirmOldestDraftEvictionForTesting {
            choice = hook(oldest)
        } else if FeedbackPanelStyle.isRunningUnderXCTest {
            choice = .cancel
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = feedbackText("Archive limit reached")
            alert.informativeText = feedbackText("Up to 10 previous unsaved drafts are kept in memory. Save a copy of the oldest unsaved draft or discard it before starting a new report.")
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
            startNewReport(preserveCurrent: true, allowEvictingOldest: true)
            completion(true)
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
            let reportBody = oldest.fullReport
            let writer = archivedDraftWriterForTesting ?? { content, target in
                try content.write(to: target, atomically: true, encoding: .utf8)
            }
            DestinationPublicationQueue.shared.enqueueConfirmedWriteWithOutcome(to: url) { [weak self] isSuperseded, releaseQueue in
                if isSuperseded() {
                    releaseQueue(.superseded)
                    Task { @MainActor in completion(false) }
                    return
                }
                let ok: Bool
                do {
                    try writer(reportBody, url)
                    ok = true
                } catch {
                    ok = false
                }
                releaseQueue(ok ? .succeeded : .failed)
                Task { @MainActor [weak self] in
                    guard let self else { completion(false); return }
                    if ok {
                        self.startNewReport(preserveCurrent: true, allowEvictingOldest: true)
                        self.setManagedStatusKey("Oldest draft saved. Started a new report.")
                        completion(true)
                    } else {
                        self.setManagedStatusKey("Could not save the report. You can copy it instead.")
                        completion(false)
                    }
                }
            }
        }
    }

    /// Restores a previously archived draft (e.g. after clicking New Report) without losing current edits (H9-53).
    @discardableResult
    func restorePreviousDraft(_ id: UUID) -> Bool {
        guard !isDiscardingDraft else { return false }
        guard let idx = previousDrafts.firstIndex(where: { $0.id == id }) else { return false }
        let target = previousDrafts.remove(at: idx)
        if hasUnsavedEditableContent {
            let outgoing = ArchivedDraft(
                incident: trackingIncident,
                notes: notes,
                diagnostics: diagnostics,
                includeDiagnostics: includeDiagnostics,
                notesEditRevision: notesEditRevision,
                diagnosticsEditRevision: diagnosticsEditRevision,
                diagnosticsContentRevision: diagnosticsContentRevision,
                explicitDiagnosticsChoice: explicitDiagnosticsChoice,
                userEditedDiagnostics: userEditedDiagnostics
            )
            // Append outgoing draft to the tail so repeated Restore clicks cycle through EVERY
            // archived draft instead of alternating forever between only the top two (H10-45).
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
        explicitDiagnosticsChoice = target.explicitDiagnosticsChoice
        userEditedDiagnostics = target.userEditedDiagnostics
        hasInitializedDiagnostics = !target.diagnostics.isEmpty || target.userEditedDiagnostics
        lastGeneratedDiagnostics = target.userEditedDiagnostics ? "" : target.diagnostics
        setManagedStatusKey("Previous draft restored.")
        isApplyingGeneratedDiagnostics = false
        isRestoringOrResetting = false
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
        let lang = AppearancePreference.shared.uiLanguage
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
        let incident = ErrorFeedback.capture(.browser)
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
                            Text(ErrorFeedback.disclosure)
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
                    if draft.discardMaterialsFailure != nil {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(feedbackText("Could not remove saved reproduction drafts from disk. Keep this report and try again."))
                                .font(.caption)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(ErrorFeedback.disclosure)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Toggle(ErrorFeedback.text("Include diagnostics"), isOn: $draft.includeDiscardFailureDiagnostics)
                                .font(.caption)
                            HStack(spacing: 8) {
                                Button(feedbackText("Try Again")) {
                                    draft.discardCurrentDraft(followUp: followUp) { discarded in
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
                            .disabled(draft.isDiscardingDraft)
                            Button(feedbackText("Save Report…"), action: save)
                                .disabled(draft.isDiscardingDraft)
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
                    .disabled(draft.isDiscardingDraft)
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
        .interfaceLayoutDirection(for: preference.uiLanguage)
    }

    private func performClearSettingsHistory() {
        let preference = AppearancePreference.shared
        let capturedID = draft.trackingIncident.id
        if let history = preference.history {
            history.clearAsync(settings: preference.diagnosticSettings) { cleared in
                Task { @MainActor in
                    draft.applyClearSettingsHistoryResult(cleared: cleared, expectingIncidentID: capturedID, regenerate: refresh)
                }
            }
        } else {
            draft.applyClearSettingsHistoryResult(cleared: false, expectingIncidentID: capturedID, regenerate: refresh)
        }
    }

    private func confirmAndStartNewReport() {
        guard !draft.isDiscardingDraft else { return }
        guard draft.hasUnsavedEditableContent else {
            draft.startNewReport(preserveCurrent: false)
            refresh()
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
        let preference = AppearancePreference.shared
        preference.observePreferenceChanges()
        // Render base report immediately from in-memory snapshot while optional preference persistence
        // runs asynchronously off the main thread so lock contention never stalls opening Feedback (H8-21, H9-38).
        preference.flushSharedPreferencesAsync { _ in }
        var history = preference.history?.snapshot() ?? SettingsHistorySnapshot()
        if preference.history == nil { history.warning = "history-unavailable-or-incomplete" }
        let base = FeedbackReport.markdown(
            settings: preference.diagnosticSettings,
            environment: DiagnosticEnvironment.current(languagePreference: preference.uiLanguage),
            history: history
        ) + UpdateDiagnostics.shared.summary()
        let requestToken = draft.applyGeneratedDiagnostics(base)
        let fileURL = NSDocumentController.shared.currentDocument?.fileURL
        DispatchQueue.global(qos: .utility).async {
            let summary = QuickLookRegistration.diagnosticSummary(fileURL: fileURL)
            DispatchQueue.main.async {
                // Require matching incident ID + request generation alongside user-edit guard (H8-26, H9-49).
                draft.appendAsyncDiagnosticsIfUnedited(
                    summary,
                    expectingBase: base,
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
        draft.saveReportAsync(to: url)
    }

    private func continueOnGitHub() {
        let report = draft.includeDiagnostics ? draft.diagnostics : nil
        let link = FeedbackIssueLink.bug(version: DisplayVersion.text(in: .main) ?? "unknown", report: report,
                                         description: "Incident: \(draft.trackingIncident.id.uuidString)\n" + draft.notes)
        if NSWorkspace.shared.open(link.url) {
            followUp.register(draft.trackingIncident)
            draft.setManagedStatusKey(link.omitted
                ? "GitHub opened with a shortened summary. Copy or save the full report if needed."
                : "GitHub opened. Review the form and submit when ready.")
        } else {
            draft.setManagedStatusKey("Could not open the browser. Copy the report or save it and try again.")
        }
    }
}
