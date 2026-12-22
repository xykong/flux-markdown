import SwiftUI
import AppKit

private func feedbackText(_ key: String) -> String {
    NSLocalizedString(key, comment: "Feedback interface")
}

/// Shared draft persisted across Report an Issue close/reopen so user edits, privacy choice,
/// and tracking incident ID are preserved until explicitly discarded.
@MainActor
final class GeneralFeedbackDraftStore: ObservableObject {
    static let shared = GeneralFeedbackDraftStore()
    @Published var includeDiagnostics = true {
        didSet {
            if oldValue != includeDiagnostics {
                diagnosticsEditRevision &+= 1
                explicitDiagnosticsChoice = true
            }
        }
    }
    @Published var trackingIncident = ErrorIncident(kind: .general, source: .app, phase: .started, environment: DiagnosticEnvironment.current())
    @Published var notes = ""
    @Published var diagnostics = "" {
        didSet {
            if oldValue != diagnostics {
                diagnosticsEditRevision &+= 1
                if !isApplyingGeneratedDiagnostics && hasInitializedDiagnostics {
                    userEditedDiagnostics = true
                }
            }
        }
    }
    @Published var status = ""
    @Published private(set) var hasInitializedDiagnostics = false
    private var userEditedDiagnostics = false
    private var isApplyingGeneratedDiagnostics = false
    var diagnosticsEditRevision: UInt64 = 0
    var explicitDiagnosticsChoice = false
    /// Tracks the last auto-generated diagnostic snapshot so Clear Settings History and late async
    /// Quick Look checks never overwrite manual edits—including deleting all text to `""` (H7-15, H8-26).
    var lastGeneratedDiagnostics = ""

    var hasUserEditedDiagnostics: Bool {
        userEditedDiagnostics
    }

    func applyGeneratedDiagnostics(_ generated: String) {
        isApplyingGeneratedDiagnostics = true
        lastGeneratedDiagnostics = generated
        diagnostics = generated
        hasInitializedDiagnostics = true
        userEditedDiagnostics = false
        isApplyingGeneratedDiagnostics = false
    }

    /// Appends late async Quick Look diagnostic summary only if diagnostics have not been edited
    /// since `expectedBase` was applied (preserving explicit empty edits, H8-26).
    func appendAsyncDiagnosticsIfUnedited(_ summary: String, expectingBase expectedBase: String) {
        guard !userEditedDiagnostics, hasInitializedDiagnostics, diagnostics == expectedBase else { return }
        applyGeneratedDiagnostics(expectedBase + summary)
    }

    /// Applies the outcome of Clear Settings History without overwriting user-edited diagnostic notes (H7-15).
    func applyClearSettingsHistoryResult(cleared: Bool, regenerate: () -> Void) {
        if !cleared {
            status = feedbackText("Could not clear settings history on disk. Try again or check disk permissions.")
            return
        }
        if hasUserEditedDiagnostics {
            status = feedbackText("Settings history cleared. Your edited diagnostic text was preserved.")
        } else {
            regenerate()
            status = feedbackText("Settings history cleared.")
        }
    }

    var fullReport: String {
        let header = "Incident: \(trackingIncident.id.uuidString)\n"
        return header + notes + (includeDiagnostics ? "\n\n" + diagnostics : "")
    }

    func makeMaterialDraft() -> IncidentDraft {
        let incidentDraft = IncidentDraft(trackingIncident)
        incidentDraft.restoreNotes(notes)
        incidentDraft.includeDiagnostics = includeDiagnostics
        incidentDraft.customDiagnostics = diagnostics
        incidentDraft.diagnosticsEditRevision = diagnosticsEditRevision
        incidentDraft.explicitDiagnosticsChoice = explicitDiagnosticsChoice
        return incidentDraft
    }

    func copyReport(using writer: (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }) -> Bool {
        if writer(fullReport) {
            status = feedbackText("Report copied.")
            return true
        } else {
            status = feedbackText("Could not copy the report. Select the text or save it instead.")
            return false
        }
    }

    func reset() {
        isApplyingGeneratedDiagnostics = true
        includeDiagnostics = true
        trackingIncident = ErrorIncident(kind: .general, source: .app, phase: .started, environment: DiagnosticEnvironment.current())
        notes = ""
        diagnostics = ""
        lastGeneratedDiagnostics = ""
        status = ""
        hasInitializedDiagnostics = false
        userEditedDiagnostics = false
        diagnosticsEditRevision = 0
        explicitDiagnosticsChoice = false
        isApplyingGeneratedDiagnostics = false
    }

    /// Starts a fresh independent general report with a new incident UUID without untracking
    /// a previously opened pending report in `My Feedback` (H8-19).
    func startNewReport() {
        reset()
    }
}

@MainActor
final class FeedbackWindowController {
    static let shared = FeedbackWindowController()
    private var window: NSWindow?

    func show() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = feedbackText("Report an Issue")
        window.contentView = NSHostingView(rootView: FeedbackView(
            draft: GeneralFeedbackDraftStore.shared,
            close: { [weak window] in window?.close() }
        ))
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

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
    let close: () -> Void
    @State private var clearConfirmation = false

    @MainActor
    init(draft: GeneralFeedbackDraftStore? = nil, close: @escaping () -> Void) {
        self.draft = draft ?? .shared
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(feedbackText("Report an Issue")).font(.title2).bold()
            Text(feedbackText("Review your report before continuing. The summary will be sent to GitHub; submitted issues are public."))
                .font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Toggle(
                    feedbackText("Check my submitted Issues for replies"),
                    isOn: Binding(get: { followUp.followRepliesEnabled }, set: { followUp.enable($0) })
                )
                Button(feedbackText("My Feedback")) { followUp.show() }
                Button(feedbackText("Attach Reproduction Materials…")) {
                    FeedbackMaterialWindow.show(draft.makeMaterialDraft())
                }
            }
            Text(feedbackText("What happened? Include steps to reproduce and what you expected."))
                .font(.headline)
            TextEditor(text: $draft.notes)
                .font(.system(size: 13)).frame(height: 95)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(NSColor.separatorColor)))
                .accessibilityLabel(feedbackText("Problem description"))
            Toggle(feedbackText("Include diagnostics and recent settings changes"), isOn: $draft.includeDiagnostics)
            Text(feedbackText("Stored locally: the latest 200 settings changes, without time expiration. Document contents and file paths are excluded."))
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $draft.diagnostics)
                .font(.system(size: 11, design: .monospaced))
                .frame(minHeight: 240)
                .disabled(!draft.includeDiagnostics)
                .opacity(draft.includeDiagnostics ? 1 : 0.5)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(NSColor.separatorColor)))
                .accessibilityLabel(feedbackText("Diagnostic report"))
            if !draft.status.isEmpty {
                Text(draft.status).font(.caption).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(feedbackText("Clear Settings History…")) { clearConfirmation = true }
                Button(feedbackText("Reset Diagnostics")) {
                    refresh()
                }
                Button(feedbackText("New Report")) {
                    draft.startNewReport()
                    refresh()
                }
                Button(feedbackText("Discard Draft")) {
                    followUp.untrack(draft.trackingIncident.id)
                    draft.reset()
                    refresh()
                }
                Spacer()
                Button(feedbackText("Copy Report")) {
                    _ = draft.copyReport()
                }
                Button(feedbackText("Save Report…"), action: save)
            }
            Divider()
            HStack {
                Text(feedbackText("You submit the issue on GitHub. A GitHub account is required."))
                    .font(.caption).foregroundColor(.secondary)
                Spacer()
                Button(feedbackText("Cancel"), action: close)
                Button(feedbackText("Continue on GitHub…"), action: continueOnGitHub)
            }
        }
        .padding(24)
        .frame(minWidth: 740, minHeight: 680)
        .onAppear(perform: refreshIfNeeded)
        .alert(isPresented: $clearConfirmation) {
            Alert(title: Text(feedbackText("Clear Settings History?")),
                  message: Text(feedbackText("This removes recorded changes and startup snapshots. Your current settings stay unchanged.")),
                  primaryButton: .destructive(Text(feedbackText("Clear"))) {
                      let preference = AppearancePreference.shared
                      let cleared = preference.history?.clear(settings: preference.diagnosticSettings) ?? false
                      draft.applyClearSettingsHistoryResult(cleared: cleared, regenerate: refresh)
                  }, secondaryButton: .cancel(Text(feedbackText("Cancel"))))
        }
        .interfaceLayoutDirection(for: AppearancePreference.shared.uiLanguage)
    }

    private func refreshIfNeeded() {
        // Only auto-populate on initial open, preserving an explicit empty edit across reopen (H8-26).
        if !draft.hasInitializedDiagnostics { refresh() }
    }

    private func refresh() {
        let preference = AppearancePreference.shared
        preference.observePreferenceChanges()
        // Render base report immediately from in-memory snapshot while optional preference persistence
        // runs asynchronously off the main thread so lock contention never stalls opening Feedback (H8-21).
        preference.flushSharedPreferencesAsync { _ in }
        var history = preference.history?.snapshot() ?? SettingsHistorySnapshot()
        if preference.history == nil { history.warning = "history-unavailable-or-incomplete" }
        let base = FeedbackReport.markdown(settings: preference.diagnosticSettings,
                                           environment: DiagnosticEnvironment.current(), history: history)
            + UpdateDiagnostics.shared.summary()
        draft.applyGeneratedDiagnostics(base)
        let fileURL = NSDocumentController.shared.currentDocument?.fileURL
        DispatchQueue.global(qos: .utility).async {
            let summary = QuickLookRegistration.diagnosticSummary(fileURL: fileURL)
            DispatchQueue.main.async {
                // Do not overwrite user edits (including explicit empty edits) while read-only checks ran (H8-26).
                draft.appendAsyncDiagnosticsIfUnedited(summary, expectingBase: base)
            }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "FluxMarkdown-report.md"
        panel.allowedFileTypes = ["md"]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try draft.fullReport.write(to: url, atomically: true, encoding: .utf8)
            draft.status = feedbackText("Report saved.")
        } catch {
            draft.status = feedbackText("Could not save the report. You can copy it instead.")
        }
    }

    private func continueOnGitHub() {
        let report = draft.includeDiagnostics ? draft.diagnostics : nil
        let link = FeedbackIssueLink.bug(version: DisplayVersion.text(in: .main) ?? "unknown", report: report,
                                         description: "Incident: \(draft.trackingIncident.id.uuidString)\n" + draft.notes)
        if NSWorkspace.shared.open(link.url) {
            followUp.register(draft.trackingIncident)
            draft.status = feedbackText(link.omitted
                ? "GitHub opened with a shortened summary. Copy or save the full report if needed."
                : "GitHub opened. Review the form and submit when ready.")
        } else {
            draft.status = feedbackText("Could not open the browser. Copy the report or save it and try again.")
        }
    }
}
