import AppKit
import SwiftUI
import UniformTypeIdentifiers

private func feedbackText(_ key: String) -> String {
    NSLocalizedString(key, comment: "Feedback interface")
}

/// Lightweight in-memory draft store for the Help → Report an Issue window.
@MainActor
final class GeneralFeedbackDraftStore: ObservableObject {
    static let shared = GeneralFeedbackDraftStore()

    @Published var includeDiagnostics = true
    @Published var trackingIncident = ErrorIncident(kind: .general, source: .app)
    @Published var notes = ""
    @Published var diagnostics = ""
    @Published var status = ""

    var fullReport: String {
        let header = "Incident: \(trackingIncident.id.uuidString)\n"
        return header + notes + (includeDiagnostics && !diagnostics.isEmpty ? "\n\n" + diagnostics : "")
    }

    @discardableResult
    func copyReport(using writer: (String) -> Bool = { SafePasteboard.write($0) }) -> Bool {
        if writer(fullReport) {
            status = feedbackText("Report copied.")
            return true
        }
        status = feedbackText("Could not copy the report. Select the text or save it instead.")
        return false
    }

    func liveMaterialDraft(for id: UUID) -> IncidentDraft? {
        guard trackingIncident.id == id else { return nil }
        let draft = IncidentDraft(trackingIncident)
        draft.notes = notes
        draft.includeDiagnostics = includeDiagnostics
        return draft
    }

    func refresh() {
        let preference = ErrorFeedback.preferenceProvider()
        let cachedEnv = DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: preference.cachedUILanguage)
        let settings = preference.cachedDiagnosticSettings
        var history = preference.history?.snapshot() ?? SettingsHistorySnapshot()
        if preference.history == nil { history.warning = "history-unavailable-or-incomplete" }
        let baseReport = FeedbackReport.markdown(settings: settings, environment: cachedEnv, history: history)
            + ErrorFeedback.updateDiagnosticsProvider().summary()
        diagnostics = baseReport

        let fileURL = NSDocumentController.shared.currentDocument?.fileURL
        let lang = preference.cachedUILanguage
        DiagnosticEnvironment.refreshAsync(languagePreference: lang) { [weak self] refreshedEnv in
            DispatchQueue.global(qos: .utility).async {
                let summary = QuickLookRegistration.diagnosticSummary(fileURL: fileURL)
                let updated = FeedbackReport.markdown(settings: settings, environment: refreshedEnv, history: history)
                    + ErrorFeedback.updateDiagnosticsProvider().summary()
                    + summary
                DispatchQueue.main.async {
                    guard let self, self.diagnostics == baseReport else { return }
                    self.diagnostics = updated
                }
            }
        }
    }
}

@MainActor
final class FeedbackWindowController {
    static let shared = FeedbackWindowController()
    private var window: NSWindow?

    func show() {
        if let window, window.isVisible {
            if !FeedbackPanelStyle.isRunningUnderXCTest {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = feedbackText("Report an Issue")
        window.contentView = NSHostingView(rootView: FeedbackView(
            store: GeneralFeedbackDraftStore.shared,
            close: { [weak window] in window?.close() }
        ))
        window.isReleasedWhenClosed = false
        window.center()
        self.window = window
        if !FeedbackPanelStyle.isRunningUnderXCTest {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    func showFeatureFallback() {
        let incident = ErrorFeedback.capture(.browser, useCachedPreferences: true)
        ErrorFeedback.present(incident, recoveryTitle: "Copy Link", recovery: {
            SafePasteboard.copyLinkWithAlertFallback(FeedbackIssueLink.feature.absoluteString)
        })
    }
}

@MainActor
struct FeedbackView: View {
    @ObservedObject var store: GeneralFeedbackDraftStore
    let close: () -> Void
    @State private var followReplies = FeedbackFollowUpController.shared.cachedFollowRepliesEnabledSnapshot
    @State private var clearConfirmation = false

    init(store: GeneralFeedbackDraftStore = .shared, close: @escaping () -> Void) {
        self.store = store
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(feedbackText("Report an Issue")).font(.title2).bold()
            Text(feedbackText("Review your report before continuing. The summary will be sent to GitHub; submitted issues are public."))
                .font(.callout).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Toggle(feedbackText("Check my submitted Issues for replies"), isOn: $followReplies)
                    .onChange(of: followReplies) { FeedbackFollowUpController.shared.enable($0) }
                Button(feedbackText("My Feedback")) { FeedbackFollowUpController.shared.show() }
                Button(feedbackText("Attach Reproduction Materials…")) {
                    let draft = IncidentDraft(store.trackingIncident)
                    draft.notes = store.notes
                    draft.includeDiagnostics = store.includeDiagnostics
                    FeedbackMaterialWindow.show(draft)
                }
            }
            Text(feedbackText("What happened? Include steps to reproduce and what you expected."))
                .font(.headline)
            TextEditor(text: $store.notes)
                .font(.system(size: 13))
                .frame(height: 95)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(NSColor.separatorColor)))
                .accessibilityLabel(feedbackText("Problem description"))
            Toggle(feedbackText("Include diagnostics and recent settings changes"), isOn: $store.includeDiagnostics)
            Text(feedbackText("Stored locally: the latest 200 settings changes, without time expiration. Document contents and file paths are excluded."))
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $store.diagnostics)
                .font(.system(size: 11, design: .monospaced))
                .frame(minHeight: 240)
                .disabled(!store.includeDiagnostics)
                .opacity(store.includeDiagnostics ? 1 : 0.5)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(NSColor.separatorColor)))
                .accessibilityLabel(feedbackText("Diagnostic report"))
            if !store.status.isEmpty {
                Text(store.status)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(feedbackText("Clear Settings History…")) { clearConfirmation = true }
                Spacer()
                Button(feedbackText("Copy Report")) { _ = store.copyReport() }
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
        .onAppear { store.refresh() }
        .alert(isPresented: $clearConfirmation) {
            Alert(
                title: Text(feedbackText("Clear Settings History?")),
                message: Text(feedbackText("This removes recorded changes and startup snapshots. Your current settings stay unchanged.")),
                primaryButton: .destructive(Text(feedbackText("Clear"))) {
                    let preference = ErrorFeedback.preferenceProvider()
                    preference.history?.clearAsync(settings: preference.cachedDiagnosticSettings) { ok in
                        Task { @MainActor in
                            if ok {
                                store.refresh()
                                store.status = feedbackText("Settings history cleared.")
                            } else {
                                store.status = feedbackText("Could not clear settings history on disk. Try again or check disk permissions.")
                            }
                        }
                    }
                },
                secondaryButton: .cancel(Text(feedbackText("Cancel")))
            )
        }
        .interfaceLayoutDirection(for: ErrorFeedback.preferenceProvider().cachedUILanguage)
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "FluxMarkdown-report.md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.fullReport.write(to: url, atomically: true, encoding: .utf8)
            store.status = feedbackText("Report saved.")
        } catch {
            store.status = feedbackText("Could not save the report. You can copy it instead.")
        }
    }

    private func continueOnGitHub() {
        let report = store.includeDiagnostics ? store.diagnostics : nil
        let link = FeedbackIssueLink.bug(
            version: DisplayVersion.text(in: .main) ?? "unknown",
            report: report,
            description: "Incident: \(store.trackingIncident.id.uuidString)\n" + store.notes
        )
        FeedbackFollowUpController.shared.register(store.trackingIncident)
        if NSWorkspace.shared.open(link.url) {
            store.status = feedbackText(link.omitted
                ? "GitHub opened with a shortened summary. Copy or save the full report if needed."
                : "GitHub opened. Review the form and submit when ready.")
        } else {
            store.status = feedbackText("Could not open the browser. Copy the report or save it and try again.")
        }
    }
}
