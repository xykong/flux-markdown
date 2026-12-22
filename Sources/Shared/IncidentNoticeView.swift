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
        // Persist edited notes in ErrorFeedback's draft cache so closing the outer alert or choosing
        // a recovery action never discards notes entered in Review Feedback (H7-17).
        ErrorFeedback.rememberEditedDraft(draft)
    }

    /// Compact shared accessory combining a selectable fallback URL with contextual feedback
    /// disclosure, diagnostics opt-out, and optional review for secondary browser/clipboard alerts (H7-27).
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

/// Native, persistent fallback for failed WebViews as well as lightweight notices.
final class IncidentNotice: NSView {
    static let didChangeVisibilityNotification = Notification.Name("FluxMarkdownIncidentNoticeVisibilityChanged")
    /// Weak-keyed per-view bottom inset table so retired views never leak entries or collide on address reuse (Q10-13).
    private static let bottomInsets = NSMapTable<NSView, NSNumber>.weakToStrongObjects()
    var failureKind: FailureKind { draft.incident.kind }
    var incidentScope: UUID { draft.incident.scope }
    var hasRenderingBlocker: Bool { draft.incident.renderingBlocker != nil }
    let attemptSequence: UInt64
    private let draft: IncidentDraft
    private let recovery: (() -> Void)?
    private let onDismiss: (() -> Void)?
    private let dismissesOnRecovery: Bool
    let isFallbackOverlay: Bool
    private var bottomConstraint: NSLayoutConstraint?
    private var buttonStack: NSStackView?
    /// Test hook for verifying fallback copy failures without mutating system pasteboard behavior.
    static var copyReportWriter: ((String) -> Bool)?

    static func setBottomInset(_ inset: CGFloat, for view: NSView) {
        let clamped = max(0, inset)
        if clamped == 0 {
            bottomInsets.removeObject(forKey: view)
        } else {
            bottomInsets.setObject(NSNumber(value: Double(clamped)), forKey: view)
        }
        for notice in view.subviews.compactMap({ $0 as? IncidentNotice }) {
            notice.bottomConstraint?.constant = -(12 + clamped)
        }
    }

    static func bottomInsetForTesting(for view: NSView) -> CGFloat {
        CGFloat(bottomInsets.object(forKey: view)?.doubleValue ?? 0)
    }

    var primaryRecoveryTitleForTesting: String? {
        buttonStack?.arrangedSubviews.compactMap { $0 as? NSButton }.first?.title
    }

    func performPrimaryRecoveryForTesting() {
        buttonStack?.arrangedSubviews.compactMap { $0 as? NSButton }.first?.performClick(nil)
    }

    static func hasVisibleNotice(in view: NSView) -> Bool {
        view.subviews.compactMap { $0 as? IncidentNotice }.contains { !$0.isHidden }
    }

    override var wantsUpdateLayer: Bool { true }
    /// A CGColor is fixed when it is made; resolve it in this view's appearance, again whenever that changes.
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            let border = isDark
                ? NSColor.white.withAlphaComponent(0.11)
                : NSColor.black.withAlphaComponent(0.09)
            layer?.borderColor = border.cgColor
            layer?.borderWidth = 1
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = isDark ? 0.42 : 0.12
            layer?.shadowRadius = 10
            layer?.shadowOffset = CGSize(width: 0, height: -2)
        }
    }
    init(
        draft: IncidentDraft,
        guidance: String? = nil,
        recoveryTitle: String? = nil,
        recovery: (() -> Void)? = nil,
        dismissesOnRecovery: Bool = true,
        onDismiss: (() -> Void)? = nil,
        isFallbackOverlay: Bool = false,
        attemptSequence: UInt64 = 0
    ) {
        self.draft = draft
        self.recovery = recovery
        self.dismissesOnRecovery = dismissesOnRecovery
        self.onDismiss = onDismiss
        self.isFallbackOverlay = isFallbackOverlay
        self.attemptSequence = attemptSequence
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(ErrorFeedback.text(draft.incident.displayTitle))
        wantsLayer = true
        layer?.cornerRadius = FeedbackPanelStyle.cardCornerRadius
        layer?.masksToBounds = false

        let titleText = ErrorFeedback.text(draft.incident.displayTitle)
        let guidanceText = ErrorFeedback.text(guidance ?? draft.incident.guidance)
        let message = NSTextField(wrappingLabelWithString: titleText + ". " + guidanceText)
        let attributed = NSMutableAttributedString(
            string: titleText + ". ",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                .foregroundColor: NSColor.labelColor,
            ]
        )
        attributed.append(NSAttributedString(
            string: guidanceText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        ))
        message.attributedStringValue = attributed

        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 8
        buttonStack = buttons
        if let recoveryTitle, recovery != nil {
            let primaryBtn = NSButton(title: ErrorFeedback.text(recoveryTitle), target: self, action: #selector(recover))
            FeedbackPanelStyle.stylePrimaryButton(primaryBtn)
            buttons.addArrangedSubview(primaryBtn)
        }
        let reportButton = NSButton(title: ErrorFeedback.text("Report This Problem"), target: self, action: #selector(report))
        FeedbackPanelStyle.styleSecondaryButton(reportButton)
        let reportHelp = ErrorFeedback.reportActionHelp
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
        let closeBtn = NSButton(title: ErrorFeedback.text("Close"), target: self, action: #selector(close))
        FeedbackPanelStyle.styleSecondaryButton(closeBtn)
        buttons.addArrangedSubview(closeBtn)
        let content = NSStackView(views: [message, buttons])
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 10; content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        message.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }
    convenience init(incident: ErrorIncident, guidance: String? = nil, recoveryTitle: String? = nil, recovery: (() -> Void)? = nil, onDismiss: (() -> Void)? = nil, attemptSequence: UInt64 = 0) {
        self.init(draft: IncidentDraft(incident), guidance: guidance, recoveryTitle: recoveryTitle, recovery: recovery, dismissesOnRecovery: true, onDismiss: onDismiss, attemptSequence: attemptSequence)
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        let orientation: NSUserInterfaceLayoutOrientation = bounds.width < 660 ? .vertical : .horizontal
        if buttonStack?.orientation != orientation { buttonStack?.orientation = orientation; buttonStack?.alignment = orientation == .vertical ? .leading : .centerY }
        super.layout()
    }
    @objc private func recover() {
        if dismissesOnRecovery { removeFromSuperview() }
        recovery?()
    }
    internal func triggerRecoveryForTesting() {
        recover()
    }
    internal var allTextFieldStringsForTesting: [String] {
        func collect(_ view: NSView) -> [String] {
            var res: [String] = []
            if let tf = view as? NSTextField { res.append(tf.stringValue) }
            for sub in view.subviews { res.append(contentsOf: collect(sub)) }
            return res
        }
        return collect(self)
    }
    @objc private func report() { ErrorFeedback.report(draft, failure: { [weak self] draft in self?.showFallback(draft) }) }
    @objc private func review() { ErrorFeedback.report(draft, review: true, failure: { [weak self] draft in self?.showFallback(draft) }) }
    @objc private func prepareMaterials() { ErrorFeedback.prepareMaterials(draft) }
    @objc private func openFollowUp() { ErrorFeedback.openFollowUp(draft.incident) }
    private func showFallback(_ draft: IncidentDraft) {
        guard let parent = superview else { return }
        Self.fallback(in: parent, draft: draft)
    }
    static var saveReportDestinationProvider: (() -> URL?)?
    static var saveReportFileWriterForTesting: ((String, URL) throws -> Void)?
    static var saveReportPublicationQueue: DestinationPublicationQueue = .shared
    static func fallback(in view: NSView, draft: IncidentDraft) {
        let status = NSTextField(wrappingLabelWithString: ErrorFeedback.text("The feedback page could not be opened. Copy the report, then use Help → Report an Issue in FluxMarkdown."))
        var selectableBox: NSScrollView?
        var selectableTextView: NSTextView?
        var saveButton: NSButton?
        weak var mountedNotice: IncidentNotice?

        let notice = IncidentNotice(draft: draft, recoveryTitle: "Copy Report", recovery: {
            let reportText = draft.finalReportText
            let copied: Bool
            if let writer = copyReportWriter {
                copied = writer(reportText)
            } else {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(reportText, forType: .string)
            }
            if copied {
                status.stringValue = ErrorFeedback.text("Report copied.")
            } else {
                status.stringValue = ErrorFeedback.text("Could not copy the report. Select the text or save it instead.")
                // Refresh existing selectable text on repeated rejection or draft edits (H10).
                if let existingTextView = selectableTextView {
                    existingTextView.string = reportText
                } else if let stack = mountedNotice?.subviews.first as? NSStackView, selectableBox == nil {
                    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 110))
                    scroll.hasVerticalScroller = true
                    scroll.autohidesScrollers = true
                    scroll.scrollerStyle = .overlay
                    scroll.borderType = .noBorder
                    scroll.wantsLayer = true
                    scroll.layer?.cornerRadius = 6
                    scroll.layer?.borderWidth = 1
                    scroll.layer?.borderColor = NSColor.separatorColor.cgColor
                    scroll.translatesAutoresizingMaskIntoConstraints = false
                    let textView = NSTextView(frame: scroll.bounds)
                    textView.isEditable = false
                    textView.isSelectable = true
                    textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                    textView.textContainerInset = NSSize(width: 8, height: 8)
                    textView.string = reportText
                    scroll.documentView = textView
                    scroll.heightAnchor.constraint(equalToConstant: 110).isActive = true
                    stack.addArrangedSubview(scroll)
                    scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                    selectableBox = scroll
                    selectableTextView = textView

                    if saveButton == nil {
                        let btn = ErrorActionButton(title: ErrorFeedback.text("Save Report…")) {
                            // Evaluate the latest draft.finalReportText lazily at Save activation so removed notes
                            // or excluded diagnostics are never written from a stale first copy attempt (H10, H5-11).
                            let latestReport = draft.finalReportText
                            selectableTextView?.string = latestReport
                            let destination: URL?
                            if let provider = saveReportDestinationProvider {
                                destination = provider()
                            } else {
                                let panel = NSSavePanel()
                                panel.nameFieldStringValue = "FluxMarkdown-Report.txt"
                                destination = panel.runModal() == .OK ? panel.url : nil
                            }
                            if let destination {
                                let writer = saveReportFileWriterForTesting ?? { report, url in
                                    try PrivateFileWriter.writeAtomic(Data(report.utf8), to: url)
                                }
                                let pubQueue = saveReportPublicationQueue
                                let ticket = pubQueue.reserveTicket()
                                pubQueue.enqueueConfirmedWrite(ticket: ticket, to: destination) { [weak mountedNotice, weak status] isSuperseded, done in
                                    guard !isSuperseded() else {
                                        done()
                                        return
                                    }
                                    let writeResult = Result { try writer(latestReport, destination) }
                                    done()
                                    DispatchQueue.main.async {
                                        guard let notice = mountedNotice, notice.superview != nil, notice.draft === draft else { return }
                                        switch writeResult {
                                        case .success:
                                            status?.stringValue = ErrorFeedback.text("Report saved.")
                                        case .failure:
                                            status?.stringValue = ErrorFeedback.text("Could not save the report.")
                                        }
                                    }
                                }
                            }
                        }
                        mountedNotice?.buttonStack?.addArrangedSubview(btn)
                        saveButton = btn
                    }
                }
            }
        }, dismissesOnRecovery: false, isFallbackOverlay: true)
        mountedNotice = notice

        if let stack = notice.subviews.first as? NSStackView { stack.insertArrangedSubview(status, at: 0) }
        // Keep the original unresolved notice hidden underneath the temporary feedback fallback
        // so copying, saving, or dismissing fallback restores the original recovery action and incident ID (Q8-07).
        mount(notice, in: view, preserveOtherKinds: true)
    }

    override func removeFromSuperview() {
        let parent = superview
        super.removeFromSuperview()
        // When a transient notice (e.g. link error or feedback fallback) closes or is removed,
        // restore the most recent unresolved hidden notice so ongoing errors remain actionable (H5-06, Q8-07).
        if let parent {
            Self.revealTopNotice(in: parent)
            NotificationCenter.default.post(name: Self.didChangeVisibilityNotification, object: parent)
        }
    }

    private static func revealTopNotice(in view: NSView) {
        let notices = view.subviews.compactMap { $0 as? IncidentNotice }
        guard !notices.isEmpty else { return }
        if notices.contains(where: { !$0.isHidden }) { return }
        notices.last?.isHidden = false
    }

    private static func isSameNoticeGroup(_ lhs: FailureKind, _ rhs: FailureKind) -> Bool {
        if lhs == rhs { return true }
        let limitGroup: Set<FailureKind> = [.previewLimit, .previewLimitBeyondApp]
        return limitGroup.contains(lhs) && limitGroup.contains(rhs)
    }

    private static func mount(_ notice: IncidentNotice, in view: NSView, preserveOtherKinds: Bool) {
        let existing = view.subviews.compactMap { $0 as? IncidentNotice }
        var keepNewerOnTop = false
        if notice.isFallbackOverlay {
            for old in existing where old.isFallbackOverlay {
                old.removeFromSuperview()
            }
            for prior in view.subviews.compactMap({ $0 as? IncidentNotice }) {
                prior.isHidden = true
            }
        } else if preserveOtherKinds {
            let hasNewerSameGroup = notice.attemptSequence > 0 && existing.contains {
                !$0.isFallbackOverlay
                    && isSameNoticeGroup($0.failureKind, notice.failureKind)
                    && $0.attemptSequence > notice.attemptSequence
            }
            if hasNewerSameGroup {
                // An older export attempt failed after a newer same-kind attempt already failed:
                // keep the newer notice on top while retaining this failed snapshot underneath (H9-12).
                keepNewerOnTop = true
            } else {
                for old in existing where !old.isFallbackOverlay && isSameNoticeGroup(old.failureKind, notice.failureKind) {
                    old.removeFromSuperview()
                }
            }
            var remaining = view.subviews.compactMap { $0 as? IncidentNotice }
            while remaining.count >= 4 {
                let oldest = remaining.removeFirst()
                oldest.removeFromSuperview()
            }
            if !keepNewerOnTop {
                for prior in remaining {
                    prior.isHidden = true
                }
            }
        } else {
            for old in existing { old.removeFromSuperview() }
        }
        notice.isHidden = keepNewerOnTop
        notice.translatesAutoresizingMaskIntoConstraints = false
        if keepNewerOnTop, let firstExisting = view.subviews.first(where: { $0 is IncidentNotice }) {
            view.addSubview(notice, positioned: .below, relativeTo: firstExisting)
        } else {
            view.addSubview(notice)
        }
        let extraInset = CGFloat(bottomInsets.object(forKey: view)?.doubleValue ?? 0)
        let bottom = notice.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -(12 + extraInset))
        notice.bottomConstraint = bottom
        NSLayoutConstraint.activate([
            notice.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            notice.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            bottom,
        ])
        NotificationCenter.default.post(name: Self.didChangeVisibilityNotification, object: view)
    }

    @objc private func close() { onDismiss?(); removeFromSuperview() }
    @discardableResult
    static func attach(
        to view: NSView,
        incident: ErrorIncident,
        guidance: String? = nil,
        recoveryTitle: String? = nil,
        recovery: (() -> Void)? = nil,
        dismissesOnRecovery: Bool = true,
        preserveOtherKinds: Bool = true,
        onDismiss: (() -> Void)? = nil,
        attemptSequence: UInt64 = 0
    ) -> IncidentNotice {
        let notice = IncidentNotice(
            draft: IncidentDraft(incident),
            guidance: guidance,
            recoveryTitle: recoveryTitle,
            recovery: recovery,
            dismissesOnRecovery: dismissesOnRecovery,
            onDismiss: onDismiss,
            attemptSequence: attemptSequence
        )
        mount(notice, in: view, preserveOtherKinds: preserveOtherKinds)
        return notice
    }

    /// Dedicated failure notice when handing a document off to FluxMarkdown fails in Quick Look (S5-31, S2-12),
    /// preserving the original incident's Report action and offering Reveal in Finder without falsely
    /// attributing non-oversized failures to file size.
    @discardableResult
    static func attachDocumentHandoffFailure(
        to view: NSView,
        incident: ErrorIncident,
        fileURL: URL?,
        isOversized: Bool = false,
        retryOpen: (() -> Void)? = nil
    ) -> IncidentNotice {
        let guidance: String
        let recoveryTitle: String?
        let recovery: (() -> Void)?
        if let fileURL {
            guidance = isOversized
                ? PreviewLimitNotice.revealGuidance
                : "Could not open this document in FluxMarkdown. Reveal it in Finder to open it manually."
            recoveryTitle = PreviewLimitNotice.revealTitle
            recovery = { NSWorkspace.shared.activateFileViewerSelecting([fileURL]) }
        } else {
            guidance = incident.guidance
            recoveryTitle = retryOpen != nil ? "Open in FluxMarkdown" : nil
            recovery = retryOpen
        }
        return attach(
            to: view,
            incident: incident,
            guidance: guidance,
            recoveryTitle: recoveryTitle,
            recovery: recovery,
            dismissesOnRecovery: false,
            preserveOtherKinds: true
        )
    }

    /// Attaches an inline destination-failure notice whose "Copy Link" recovery checks pasteboard
    /// success and reveals a selectable link/path without removing the notice if copying fails.
    static func attachCopyLinkFailure(
        to view: NSView,
        incident: ErrorIncident,
        text: String,
        writer: @escaping (String) -> Bool = { SafePasteboard.write($0) }
    ) {
        weak var mountedNotice: IncidentNotice?
        var selectableField: NSTextField?
        var failureLabel: NSTextField?

        let notice = IncidentNotice(draft: IncidentDraft(incident), recoveryTitle: "Copy Link", recovery: {
            if writer(text) {
                mountedNotice?.removeFromSuperview()
                return
            }
            guard let stack = mountedNotice?.subviews.first as? NSStackView, selectableField == nil else { return }
            let label = NSTextField(wrappingLabelWithString: ErrorFeedback.text("Could not copy the link. Select it below to copy manually."))
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            let field = NSTextField(wrappingLabelWithString: text)
            field.isSelectable = true
            field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            stack.addArrangedSubview(label)
            stack.addArrangedSubview(field)
            label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            failureLabel = label
            selectableField = field
            _ = failureLabel
        }, dismissesOnRecovery: false)
        mountedNotice = notice

        mount(notice, in: view, preserveOtherKinds: true)
    }
}

/// Checked pasteboard helper for destination-copy recovery actions; never drops a failed write silently.
enum SafePasteboard {
    /// Test override for deterministic pasteboard failure verification.
    static var writerOverride: ((String) -> Bool)?

    @discardableResult
    static func write(_ text: String) -> Bool {
        if let override = writerOverride {
            return override(text)
        }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    @discardableResult
    static func copyLinkWithAlertFallback(
        _ text: String,
        writer: (String) -> Bool = { SafePasteboard.write($0) },
        presentAlert: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) -> Bool {
        if writer(text) { return true }
        let alert = NSAlert()
        alert.messageText = ErrorFeedback.text("Could not copy the link. Select it below to copy manually.")
        let field = NSTextField(wrappingLabelWithString: text)
        field.isSelectable = true
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        field.frame = NSRect(x: 0, y: 0, width: 420, height: 42)
        alert.accessoryView = field
        alert.addButton(withTitle: ErrorFeedback.text("Try Again"))
        alert.addButton(withTitle: ErrorFeedback.text("Close"))
        if presentAlert(alert) == .alertFirstButtonReturn {
            if writer(text) { return true }
            // Keep the selectable URL visible with explicit feedback on a second clipboard failure.
            let finalAlert = NSAlert()
            finalAlert.messageText = ErrorFeedback.text("Could not copy the link. Select it below to copy manually.")
            let finalField = NSTextField(wrappingLabelWithString: text)
            finalField.isSelectable = true
            finalField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            finalField.frame = NSRect(x: 0, y: 0, width: 420, height: 42)
            finalAlert.accessoryView = finalField
            finalAlert.addButton(withTitle: ErrorFeedback.text("Close"))
            _ = presentAlert(finalAlert)
            return false
        }
        return false
    }
}
