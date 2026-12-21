import AppKit

final class IncidentFeedbackControls: NSStackView {
    private let draft: IncidentDraft
    init(draft: IncidentDraft, prepareMaterials: (() -> Void)? = nil) {
        self.draft = draft
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 90))
        orientation = .vertical; alignment = .leading; spacing = 8
        let info = NSTextField(wrappingLabelWithString: ErrorFeedback.disclosure)
        info.font = .systemFont(ofSize: 11); info.textColor = .secondaryLabelColor
        let include = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: self, action: #selector(toggle(_:)))
        include.state = draft.includeDiagnostics ? .on : .off
        let inspect = NSButton(title: ErrorFeedback.text("Review Feedback…"), target: self, action: #selector(review))
        addArrangedSubview(info); addArrangedSubview(include); addArrangedSubview(inspect)
        addArrangedSubview(ErrorActionButton(title: ErrorFeedback.text("Attach Reproduction Materials…")) {
            if let prepareMaterials { prepareMaterials() } else { ErrorFeedback.prepareMaterials(draft) }
        })
        if Bundle.main.bundleIdentifier != "com.xykong.Markdown.QuickLook" {
            let follow = NSButton(checkboxWithTitle: ErrorFeedback.text("Check my submitted Issues for replies"), target: self, action: #selector(toggleFollow(_:)))
            follow.state = ErrorFeedback.followRepliesEnabled?() == false ? .off : .on; addArrangedSubview(follow)
        }
        info.widthAnchor.constraint(equalToConstant: 420).isActive = true
    }
    required init?(coder: NSCoder) { nil }
    @objc private func toggleFollow(_ sender: NSButton) { ErrorFeedback.setFollowReplies?(sender.state == .on) }
    @objc private func toggle(_ sender: NSButton) { draft.includeDiagnostics = sender.state == .on }
    @objc private func review() {
        // Optional inspection works even while an error alert has a modal runloop.
        let alert = NSAlert(); alert.messageText = ErrorFeedback.text("Review Feedback…")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 300))
        let view = NSTextView(frame: scroll.bounds); view.isEditable = false; view.string = draft.report
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular); scroll.documentView = view; scroll.hasVerticalScroller = true
        let notesScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 80))
        let notes = NSTextView(frame: notesScroll.bounds); notes.isRichText = false; notes.string = draft.notes
        notesScroll.documentView = notes; notesScroll.hasVerticalScroller = true
        let stack = NSStackView(views: [scroll, NSTextField(labelWithString: ErrorFeedback.text("Additional details (optional)")), notesScroll])
        stack.orientation = .vertical; stack.frame = NSRect(x: 0, y: 0, width: 520, height: 410)
        scroll.widthAnchor.constraint(equalToConstant: 520).isActive = true; scroll.heightAnchor.constraint(equalToConstant: 300).isActive = true
        notesScroll.widthAnchor.constraint(equalToConstant: 520).isActive = true; notesScroll.heightAnchor.constraint(equalToConstant: 80).isActive = true
        alert.accessoryView = stack; alert.addButton(withTitle: ErrorFeedback.text("Done")); alert.runModal()
        draft.notes = notes.string
    }
}

/// Native, persistent fallback for failed WebViews as well as lightweight notices.
final class IncidentNotice: NSView {
    var failureKind: FailureKind { draft.incident.kind }
    var incidentScope: UUID { draft.incident.scope }
    private let draft: IncidentDraft
    private let recovery: (() -> Void)?
    private let onDismiss: (() -> Void)?
    private var buttonStack: NSStackView?
    override var wantsUpdateLayer: Bool { true }
    /// A CGColor is fixed when it is made; resolve it in this view's appearance, again whenever that changes.
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor }
    }
    init(incident: ErrorIncident, guidance: String? = nil, recoveryTitle: String? = nil, recovery: (() -> Void)? = nil, onDismiss: (() -> Void)? = nil) {
        draft = IncidentDraft(incident); self.recovery = recovery; self.onDismiss = onDismiss
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(ErrorFeedback.text(incident.kind.title))
        wantsLayer = true; layer?.cornerRadius = 8
        let message = NSTextField(wrappingLabelWithString: ErrorFeedback.text(incident.kind.title) + ". " + ErrorFeedback.text(guidance ?? incident.guidance))
        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 8
        buttonStack = buttons
        if let recoveryTitle, recovery != nil { buttons.addArrangedSubview(NSButton(title: ErrorFeedback.text(recoveryTitle), target: self, action: #selector(recover))) }
        let reportButton = NSButton(title: ErrorFeedback.text("Report This Problem"), target: self, action: #selector(report))
        let reportHelp = ErrorFeedback.text("Opens GitHub with this error and system information. You confirm publication there.")
        reportButton.toolTip = reportHelp
        reportButton.setAccessibilityHelp(reportHelp)
        buttons.addArrangedSubview(reportButton)

        let options = NSPopUpButton(frame: .zero, pullsDown: true)
        let optionsTitle = ErrorFeedback.text("Feedback Options")
        options.addItem(withTitle: optionsTitle)
        options.setAccessibilityLabel(optionsTitle)
        options.toolTip = ErrorFeedback.disclosure
        options.setAccessibilityHelp(ErrorFeedback.disclosure)
        for (title, action) in [("Review Feedback…", #selector(review)),
                                ("Attach Reproduction Materials…", #selector(prepareMaterials)),
                                ("My Feedback", #selector(openFollowUp))] {
            let item = NSMenuItem(title: ErrorFeedback.text(title), action: action, keyEquivalent: "")
            item.target = self
            options.menu?.addItem(item)
        }
        buttons.addArrangedSubview(options)
        buttons.addArrangedSubview(NSButton(title: ErrorFeedback.text("Close"), target: self, action: #selector(close)))
        let content = NSStackView(views: [message, buttons])
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 6; content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        message.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12), content.topAnchor.constraint(equalTo: topAnchor, constant: 10), content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)])
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        let orientation: NSUserInterfaceLayoutOrientation = bounds.width < 660 ? .vertical : .horizontal
        if buttonStack?.orientation != orientation { buttonStack?.orientation = orientation; buttonStack?.alignment = orientation == .vertical ? .leading : .centerY }
        super.layout()
    }
    @objc private func recover() { removeFromSuperview(); recovery?() }
    @objc private func report() { ErrorFeedback.report(draft, failure: { [weak self] draft in self?.showFallback(draft) }) }
    @objc private func review() { ErrorFeedback.report(draft, review: true, failure: { [weak self] draft in self?.showFallback(draft) }) }
    @objc private func prepareMaterials() { ErrorFeedback.prepareMaterials(draft) }
    @objc private func openFollowUp() { ErrorFeedback.openFollowUp(draft.incident) }
    private func showFallback(_ draft: IncidentDraft) {
        guard let parent = superview else { return }
        Self.fallback(in: parent, draft: draft)
    }
    static func fallback(in view: NSView, draft: IncidentDraft) {
        let status = NSTextField(wrappingLabelWithString: ErrorFeedback.text("The feedback page could not be opened. Copy the report, then use Help → Report an Issue in FluxMarkdown."))
        let notice = IncidentNotice(incident: draft.incident, recoveryTitle: "Copy Report", recovery: {
            NSPasteboard.general.clearContents()
            let copied = NSPasteboard.general.setString(draft.report, forType: .string)
            status.stringValue = ErrorFeedback.text(copied ? "Report copied." : "Could not copy the report. Select the text or save it instead.")
        })
        for old in view.subviews.compactMap({ $0 as? IncidentNotice }) { old.removeFromSuperview() }
        if let stack = notice.subviews.first as? NSStackView { stack.insertArrangedSubview(status, at: 0) }
        notice.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(notice)
        NSLayoutConstraint.activate([notice.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12), notice.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12), notice.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12)])
    }
    @objc private func close() { onDismiss?(); removeFromSuperview() }
    static func attach(to view: NSView, incident: ErrorIncident, guidance: String? = nil, recoveryTitle: String? = nil, recovery: (() -> Void)? = nil, onDismiss: (() -> Void)? = nil) {
        for existing in view.subviews.compactMap({ $0 as? IncidentNotice }) { existing.removeFromSuperview() }
        let notice = IncidentNotice(incident: incident, guidance: guidance, recoveryTitle: recoveryTitle, recovery: recovery, onDismiss: onDismiss)
        notice.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(notice)
        NSLayoutConstraint.activate([notice.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12), notice.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12), notice.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12)])
    }
}
