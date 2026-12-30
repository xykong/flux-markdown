import AppKit

final class IncidentFeedbackControls: NSStackView {
    private let draft: IncidentDraft
    private let infoLabel: NSTextField
    private let includeCheckbox: NSButton
    private let onIncludeDiagnosticsChanged: ((Bool) -> Void)?

    internal var disclosureTextForTesting: String { infoLabel.stringValue }
    internal func setIncludeDiagnosticsForTesting(_ enabled: Bool) {
        includeCheckbox.state = enabled ? .on : .off
        toggle(includeCheckbox)
    }

    init(
        draft: IncidentDraft,
        prepareMaterials: (() -> Void)? = nil,
        onIncludeDiagnosticsChanged: ((Bool) -> Void)? = nil
    ) {
        self.draft = draft
        self.onIncludeDiagnosticsChanged = onIncludeDiagnosticsChanged
        draft.prepareDefaultContent()
        let disclosureText = ErrorFeedback.alertDisclosure(includeDiagnostics: draft.includeDiagnostics)
        let info = NSTextField(wrappingLabelWithString: disclosureText)
        self.infoLabel = info
        let include = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
        self.includeCheckbox = include
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 90))
        orientation = .vertical
        alignment = .leading
        spacing = 8
        info.font = .systemFont(ofSize: 11)
        info.textColor = .secondaryLabelColor
        include.target = self
        include.action = #selector(toggle(_:))
        include.state = draft.includeDiagnostics ? .on : .off
        include.setAccessibilityHelp(disclosureText)
        let inspect = NSButton(title: ErrorFeedback.text("Review Feedback…"), target: self, action: #selector(review))
        addArrangedSubview(info)
        addArrangedSubview(include)
        addArrangedSubview(inspect)
        addArrangedSubview(ErrorActionButton(title: ErrorFeedback.text("Attach Reproduction Materials…")) {
            if let prepareMaterials { prepareMaterials() } else { ErrorFeedback.prepareMaterials(draft) }
        })
        if !ErrorFeedback.isQuickLookProcess {
            let follow = NSButton(checkboxWithTitle: ErrorFeedback.text("Check my submitted Issues for replies"), target: self, action: #selector(toggleFollow(_:)))
            follow.state = ErrorFeedback.followRepliesEnabled?() == false ? .off : .on
            addArrangedSubview(follow)
        }
        info.widthAnchor.constraint(equalToConstant: 420).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    @objc private func toggleFollow(_ sender: NSButton) {
        ErrorFeedback.setFollowReplies?(sender.state == .on)
    }

    @objc private func toggle(_ sender: NSButton) {
        draft.includeDiagnostics = sender.state == .on
        let updated = ErrorFeedback.alertDisclosure(includeDiagnostics: draft.includeDiagnostics)
        infoLabel.stringValue = updated
        includeCheckbox.setAccessibilityHelp(updated)
        onIncludeDiagnosticsChanged?(draft.includeDiagnostics)
    }

    internal func previewedReviewReportForTesting() -> String {
        draft.prepareDefaultContent()
        return draft.finalReportText
    }

    internal func applyReviewedNotesForTesting(_ value: String) {
        if value != draft.notes { draft.restoreNotes(value) }
        ErrorFeedback.rememberEditedDraft(draft)
    }

    @objc private func review() {
        draft.prepareDefaultContent()
        let alert = NSAlert()
        alert.messageText = ErrorFeedback.text("Review Feedback…")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 300))
        let view = NSTextView(frame: scroll.bounds)
        view.isEditable = false
        view.string = draft.finalReportText
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        let notesScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 80))
        let notes = NSTextView(frame: notesScroll.bounds)
        notes.isRichText = false
        notes.string = draft.notes
        notesScroll.documentView = notes
        notesScroll.hasVerticalScroller = true
        let stack = NSStackView(views: [scroll, NSTextField(labelWithString: ErrorFeedback.text("Additional details (optional)")), notesScroll])
        stack.orientation = .vertical
        stack.frame = NSRect(x: 0, y: 0, width: 520, height: 410)
        scroll.widthAnchor.constraint(equalToConstant: 520).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 300).isActive = true
        notesScroll.widthAnchor.constraint(equalToConstant: 520).isActive = true
        notesScroll.heightAnchor.constraint(equalToConstant: 80).isActive = true
        alert.accessoryView = stack
        alert.addButton(withTitle: ErrorFeedback.text("Done"))
        alert.runModal()
        if notes.string != draft.notes { draft.restoreNotes(notes.string) }
        ErrorFeedback.rememberEditedDraft(draft)
    }

    static func makeFallbackAccessory(address: String, draft: IncidentDraft) -> NSView {
        let field = NSTextField(wrappingLabelWithString: address)
        field.isSelectable = true
        field.font = .systemFont(ofSize: 12)
        field.translatesAutoresizingMaskIntoConstraints = false
        let controls = IncidentFeedbackControls(draft: draft)
        controls.translatesAutoresizingMaskIntoConstraints = false
        let container = NSStackView(views: [field, controls])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 10
        container.frame = NSRect(x: 0, y: 0, width: 420, height: 150)
        field.widthAnchor.constraint(equalToConstant: 420).isActive = true
        controls.widthAnchor.constraint(equalToConstant: 420).isActive = true
        container.layoutSubtreeIfNeeded()
        let fitted = container.fittingSize
        container.frame = NSRect(x: 0, y: 0, width: 420, height: max(130, fitted.height))
        return container
    }
}

/// Checked pasteboard helper for destination-copy recovery actions.
enum SafePasteboard {
    static var writerOverride: ((String) -> Bool)?

    @discardableResult
    static func write(_ text: String) -> Bool {
        if let override = writerOverride { return override(text) }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    @discardableResult
    static func copyLinkWithAlertFallback(
        _ text: String,
        writer: (String) -> Bool = { SafePasteboard.write($0) },
        presentAlert: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        onReport: ((ErrorIncident) -> Void)? = nil
    ) -> Bool {
        if writer(text) { return true }
        let incident = ErrorFeedback.capture(.copy, stage: "copy-link", useCachedPreferences: Thread.isMainThread)
        let draft = IncidentDraft(incident)
        let triggerReport: () -> Void = {
            if let onReport {
                onReport(incident)
            } else {
                draft.prepareDefaultContent()
                ErrorFeedback.report(draft, onDeliveryFailure: { failedDraft, unconfirmed in
                    ErrorFeedback.showDraft(failedDraft, failed: true, unconfirmed: unconfirmed)
                }, onTrackingPending: { pendingDraft in
                    ErrorFeedback.showDraft(pendingDraft, failed: false, trackingPending: true)
                })
            }
        }
        let alert = NSAlert()
        alert.messageText = ErrorFeedback.text("Could not copy the link. Select it below to copy manually.")
        alert.accessoryView = IncidentFeedbackControls.makeFallbackAccessory(address: text, draft: draft)
        alert.addButton(withTitle: ErrorFeedback.text("Try Again"))
        alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
        alert.addButton(withTitle: ErrorFeedback.text("Close"))
        let firstResponse = presentAlert(alert)
        if firstResponse == .alertFirstButtonReturn {
            if writer(text) { return true }
            let finalAlert = NSAlert()
            finalAlert.messageText = ErrorFeedback.text("Could not copy the link. Select it below to copy manually.")
            finalAlert.accessoryView = IncidentFeedbackControls.makeFallbackAccessory(address: text, draft: draft)
            finalAlert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
            finalAlert.addButton(withTitle: ErrorFeedback.text("Close"))
            if presentAlert(finalAlert) == .alertFirstButtonReturn {
                triggerReport()
            }
            return false
        }
        if firstResponse == .alertSecondButtonReturn { triggerReport() }
        return false
    }
}
