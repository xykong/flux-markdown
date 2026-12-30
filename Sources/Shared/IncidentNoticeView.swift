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
        // QS-09: Prepare default summary notes before presenting review controls so the preview
        // matches what will be submitted and clearing the field stays empty.
        draft.prepareDefaultContent()
        // Alert feedback controls submit directly to GitHub via "Report This Problem" (`review: false`),
        // deriving disclosure dynamically from `draft.includeDiagnostics` so opting out updates
        // both visible copy and accessibility help immediately (Q15-13, Q32-08).
        let disclosureText = ErrorFeedback.alertDisclosure(includeDiagnostics: draft.includeDiagnostics)
        let info = NSTextField(wrappingLabelWithString: disclosureText)
        self.infoLabel = info
        let include = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
        self.includeCheckbox = include
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: 90))
        orientation = .vertical; alignment = .leading; spacing = 8
        info.font = .systemFont(ofSize: 11); info.textColor = .secondaryLabelColor
        include.target = self; include.action = #selector(toggle(_:))
        include.state = draft.includeDiagnostics ? .on : .off
        include.setAccessibilityHelp(disclosureText)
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
    @objc private func toggle(_ sender: NSButton) {
        draft.includeDiagnostics = sender.state == .on
        let updated = ErrorFeedback.alertDisclosure(includeDiagnostics: draft.includeDiagnostics)
        infoLabel.stringValue = updated
        includeCheckbox.setAccessibilityHelp(updated)
        onIncludeDiagnosticsChanged?(draft.includeDiagnostics)
    }
    internal func previewedReviewReportForTesting() -> String {
        draft.prepareDefaultContent()
        // R42 F-21: Preview the exact prepared report header (including Incident ID & attachment
        // reference) that will be prefilled in GitHub, with diagnostics both on and off.
        return draft.finalReportText
    }

    internal func applyReviewedNotesForTesting(_ value: String) {
        if value != draft.notes {
            draft.restoreNotes(value)
        }
        ErrorFeedback.rememberEditedDraft(draft)
    }

    @objc private func review() {
        // Optional inspection works even while an error alert has a modal runloop.
        draft.prepareDefaultContent()
        let alert = NSAlert(); alert.messageText = ErrorFeedback.text("Review Feedback…")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 300))
        let view = NSTextView(frame: scroll.bounds); view.isEditable = false; view.string = draft.finalReportText
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular); scroll.documentView = view; scroll.hasVerticalScroller = true
        let notesScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 80))
        let notes = NSTextView(frame: notesScroll.bounds); notes.isRichText = false; notes.string = draft.notes
        notesScroll.documentView = notes; notesScroll.hasVerticalScroller = true
        let stack = NSStackView(views: [scroll, NSTextField(labelWithString: ErrorFeedback.text("Additional details (optional)")), notesScroll])
        stack.orientation = .vertical; stack.frame = NSRect(x: 0, y: 0, width: 520, height: 410)
        scroll.widthAnchor.constraint(equalToConstant: 520).isActive = true; scroll.heightAnchor.constraint(equalToConstant: 300).isActive = true
        notesScroll.widthAnchor.constraint(equalToConstant: 520).isActive = true; notesScroll.heightAnchor.constraint(equalToConstant: 80).isActive = true
        alert.accessoryView = stack; alert.addButton(withTitle: ErrorFeedback.text("Done")); alert.runModal()
        // QS-09 & QS-02: Record edited or cleared notes via `restoreNotes` so intentionally
        // leaving the field empty stays empty, while unchanged default summary notes retain their
        // auto-generated marker so toggling diagnostics afterward updates App version cleanly.
        if notes.string != draft.notes {
            draft.restoreNotes(notes.string)
        }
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
    /// Weak-keyed per-host document token so replacing a notice in place keeps delayed Report/Review
    /// failure fallbacks reachable while genuine document switches or view disposal drop stale replies (Q14-07).
    private static let documentTokens = NSMapTable<NSView, NSUUID>.weakToStrongObjects()

    private final class ExplicitDismissalFlag {
        var dismissed = false
    }

    var failureKind: FailureKind { draft.incident.kind }
    internal var draftForTesting: IncidentDraft { draft }
    var incidentScope: UUID { draft.incident.scope }
    var hasRenderingBlocker: Bool { draft.incident.renderingBlocker != nil }
    let attemptSequence: UInt64
    let noticeGroupKey: String?
    /// True ONLY when this notice's primary recovery closure genuinely triggers PDF export and may
    /// safely be relabeled to "Export Again" after a same-file reload advances the incident scope (R61 H-F06).
    let relabelsAsExportAgainOnSameFileReload: Bool
    private let draft: IncidentDraft
    private var guidanceKey: String?
    private var recoveryTitleKey: String?
    private let recovery: (() -> Void)?
    private let onDismiss: (() -> Void)?
    private let dismissesOnRecovery: Bool
    let isFallbackOverlay: Bool
    let isTrackingPendingOverlay: Bool
    private let dismissalFlag = ExplicitDismissalFlag()
    private var bottomConstraint: NSLayoutConstraint?
    private var buttonStack: NSStackView?
    private var messageLabel: NSTextField?
    private var primaryRecoveryButton: NSButton?
    private var reportButtonView: NSButton?
    private var optionsPopupButton: NSPopUpButton?
    private var closeButtonView: NSButton?
    private weak var fallbackSelectableBox: NSScrollView?
    private weak var fallbackSelectableTextView: NSTextView?
    private weak var fallbackActionButton: NSButton?
    private var fallbackActionTitleKey: String?
    /// R43 F-09: Tracks which Quick Look feedback transport created this fallback overlay and how
    /// to retire or update it once a retry of that matching Review Feedback handoff confirms.
    private var fallbackTransport: ErrorFeedback.QuickLookFeedbackTransport?
    private var onFallbackReviewConfirmed: (() -> Void)?
    private struct FallbackPreservedConflictEntry {
        let id: UUID
        let button: ErrorActionButton
        let titleKey: String
        let preservedURL: URL
        let attemptID: UInt64
    }
    private var preservedConflictEntries: [FallbackPreservedConflictEntry] = []
    internal var fallbackActionTitleKeyForTesting: String? { fallbackActionTitleKey }
    internal var preservedConflictTitleKeyForTesting: String? { preservedConflictEntries.last?.titleKey }
    internal var preservedConflictActionCountForTesting: Int { preservedConflictEntries.count }
    internal var preservedConflictURLsForTesting: [URL] { preservedConflictEntries.map(\.preservedURL) }
    private var refreshAdditionalLocalization: (() -> Void)?
    private let contentStack = NSStackView()
    private let outerScrollView = NSScrollView()
    private let flippedDocumentView = FlippedNoticeDocumentView()
    private var preferredScrollHeightConstraint: NSLayoutConstraint?
    private var saveReportAttemptID: UInt64 = 0
    /// Test hook for verifying fallback copy failures without mutating system pasteboard behavior.
    static var copyReportWriter: ((String) -> Bool)?
    /// Test hook capturing detached Save Report failures (after close or starting another destination save) (Q14-11).
    static var detachedSaveFailurePresenterForTesting: ((IncidentDraft, String, URL, Error, @escaping () -> Void) -> Void)?

    private final class FlippedNoticeDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    internal var contentStackForTesting: NSStackView { contentStack }
    internal var outerScrollViewForTesting: NSScrollView { outerScrollView }
    internal var incidentForTesting: ErrorIncident { draft.incident }

    static func setDocumentToken(_ token: UUID?, for view: NSView) {
        if let token {
            documentTokens.setObject(token as NSUUID, forKey: view)
        } else {
            documentTokens.removeObject(forKey: view)
        }
    }

    static func documentToken(for view: NSView?) -> UUID? {
        guard let view else { return nil }
        return documentTokens.object(forKey: view) as UUID?
    }

    static func setBottomInset(_ inset: CGFloat, for view: NSView) {
        let clamped = max(0, inset)
        if clamped == 0 {
            bottomInsets.removeObject(forKey: view)
        } else {
            bottomInsets.setObject(NSNumber(value: Double(clamped)), forKey: view)
        }
        for notice in view.subviews.compactMap({ $0 as? IncidentNotice }) {
            notice.bottomConstraint?.constant = -(12 + clamped)
            notice.updatePreferredScrollHeight()
            notice.needsLayout = true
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
        isTrackingPendingOverlay: Bool = false,
        attemptSequence: UInt64 = 0,
        noticeGroupKey: String? = nil,
        relabelsAsExportAgainOnSameFileReload: Bool = false
    ) {
        self.draft = draft
        self.guidanceKey = guidance
        self.recoveryTitleKey = recoveryTitle
        self.recovery = recovery
        self.dismissesOnRecovery = dismissesOnRecovery
        self.onDismiss = onDismiss
        self.isFallbackOverlay = isFallbackOverlay
        self.isTrackingPendingOverlay = isTrackingPendingOverlay
        self.attemptSequence = attemptSequence
        self.noticeGroupKey = noticeGroupKey
        self.relabelsAsExportAgainOnSameFileReload = relabelsAsExportAgainOnSameFileReload
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        wantsLayer = true
        layer?.cornerRadius = FeedbackPanelStyle.cardCornerRadius
        layer?.masksToBounds = false

        let message = NSTextField(wrappingLabelWithString: "")
        messageLabel = message

        let buttons = NSStackView(); buttons.orientation = .horizontal; buttons.spacing = 8
        buttonStack = buttons
        if recoveryTitle != nil, recovery != nil {
            let primaryBtn = NSButton(title: "", target: self, action: #selector(recover))
            FeedbackPanelStyle.stylePrimaryButton(primaryBtn)
            buttons.addArrangedSubview(primaryBtn)
            primaryRecoveryButton = primaryBtn
        }
        let reportButton = NSButton(title: "", target: self, action: #selector(report))
        FeedbackPanelStyle.styleSecondaryButton(reportButton)
        buttons.addArrangedSubview(reportButton)
        reportButtonView = reportButton

        let options = NSPopUpButton(frame: .zero, pullsDown: true)
        options.addItem(withTitle: "")
        for action in [#selector(review), #selector(prepareMaterials), #selector(openFollowUp)] {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            item.target = self
            options.menu?.addItem(item)
        }
        buttons.addArrangedSubview(options)
        optionsPopupButton = options

        let closeBtn = NSButton(title: "", target: self, action: #selector(close))
        FeedbackPanelStyle.styleSecondaryButton(closeBtn)
        buttons.addArrangedSubview(closeBtn)
        closeButtonView = closeBtn

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 10
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.addArrangedSubview(message)
        contentStack.addArrangedSubview(buttons)

        // Wrap notice content in a bounded vertical scroll container so even minimum-sized
        // Quick Look windows (320×240 with a 52pt truncation inset) keep status, guidance,
        // selectable report text, recovery controls, and Close reachable in LTR and RTL (Q13-13).
        outerScrollView.drawsBackground = false
        outerScrollView.hasVerticalScroller = true
        outerScrollView.hasHorizontalScroller = false
        outerScrollView.autohidesScrollers = true
        outerScrollView.scrollerStyle = .overlay
        outerScrollView.borderType = .noBorder
        outerScrollView.wantsLayer = true
        outerScrollView.layer?.cornerRadius = FeedbackPanelStyle.cardCornerRadius
        outerScrollView.layer?.masksToBounds = true
        outerScrollView.translatesAutoresizingMaskIntoConstraints = false

        flippedDocumentView.translatesAutoresizingMaskIntoConstraints = false
        flippedDocumentView.addSubview(contentStack)
        outerScrollView.documentView = flippedDocumentView
        addSubview(outerScrollView)

        message.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        let prefHeight = outerScrollView.heightAnchor.constraint(equalToConstant: 80)
        prefHeight.priority = .defaultHigh
        preferredScrollHeightConstraint = prefHeight

        NSLayoutConstraint.activate([
            outerScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            outerScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            outerScrollView.topAnchor.constraint(equalTo: topAnchor),
            outerScrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            prefHeight,

            flippedDocumentView.widthAnchor.constraint(equalTo: outerScrollView.contentView.widthAnchor),
            contentStack.leadingAnchor.constraint(equalTo: flippedDocumentView.leadingAnchor, constant: 14),
            contentStack.trailingAnchor.constraint(equalTo: flippedDocumentView.trailingAnchor, constant: -14),
            contentStack.topAnchor.constraint(equalTo: flippedDocumentView.topAnchor, constant: 12),
            contentStack.bottomAnchor.constraint(equalTo: flippedDocumentView.bottomAnchor, constant: -12),
        ])
        // Always apply the active localization layout direction at construction so newly created
        // notices match an in-process language override (e.g. English -> Arabic; Q22-55).
        refreshLocalization(applyLayoutDirection: true)
    }

    var guidanceKeyForTesting: String? { guidanceKey }
    var recoveryTitleKeyForTesting: String? { recoveryTitleKey }

    /// Updates the displayed guidance key in place (e.g., when switching Preview -> Source hides
    /// Follow Changes while the truncation incident and primary recovery remain identical) (Q30-10).
    func updateGuidanceKey(_ newKey: String?) {
        guard guidanceKey != newKey else { return }
        guidanceKey = newKey
        refreshLocalization(applyLayoutDirection: false)
    }

    /// Updates the primary recovery button title key in place while keeping the frozen incident
    /// and diagnostics untouched (H32-05).
    func updateRecoveryTitleKey(_ newKey: String?) {
        guard recoveryTitleKey != newKey else { return }
        recoveryTitleKey = newKey
        refreshLocalization(applyLayoutDirection: false)
    }

    /// Re-resolves all localized text, tooltips, accessibility help, menu items, and layout direction
    /// on an already-mounted notice after an in-place language change while preserving the incident,
    /// draft, dismissal state, and recovery closure (Q17-14).
    func refreshLocalization(applyLayoutDirection: Bool = true) {
        if applyLayoutDirection {
            let direction: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
            userInterfaceLayoutDirection = direction
            outerScrollView.userInterfaceLayoutDirection = direction
            flippedDocumentView.userInterfaceLayoutDirection = direction
            contentStack.userInterfaceLayoutDirection = direction
            buttonStack?.userInterfaceLayoutDirection = direction
        }
        let titleText = ErrorFeedback.text(draft.incident.displayTitle)
        let guidanceText = ErrorFeedback.text(guidanceKey ?? draft.incident.guidance)
        setAccessibilityLabel(titleText)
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
        messageLabel?.attributedStringValue = attributed

        if let recoveryTitleKey {
            primaryRecoveryButton?.title = ErrorFeedback.text(recoveryTitleKey)
        }
        let reportHelp = ErrorFeedback.reportActionHelp(includeDiagnostics: draft.includeDiagnostics)
        reportButtonView?.title = ErrorFeedback.text("Report This Problem")
        reportButtonView?.toolTip = reportHelp
        reportButtonView?.setAccessibilityHelp(reportHelp)

        let hasCapturedDocument = draft.materialContext?.document != nil
        let reviewHelp = ErrorFeedback.reviewActionHelp(hasCapturedDocument: hasCapturedDocument)
        let optionsTitle = ErrorFeedback.text("Feedback Options")
        // Q35-11: Use local-review help on Feedback Options in BOTH Quick Look and Host App
        // (Report This Problem retains `reportActionHelp` for direct GitHub submission).
        let optionsHelp = reviewHelp
        if let options = optionsPopupButton {
            if let titleItem = options.item(at: 0) {
                titleItem.title = optionsTitle
            }
            options.setAccessibilityLabel(optionsTitle)
            options.toolTip = optionsHelp
            options.setAccessibilityHelp(optionsHelp)
            let menuKeys: [(Selector, String)] = [
                (#selector(review), "Review Feedback…"),
                (#selector(prepareMaterials), "Attach Reproduction Materials…"),
                (#selector(openFollowUp), "My Feedback"),
            ]
            for (selector, key) in menuKeys {
                if let item = options.menu?.items.first(where: { $0.action == selector }) {
                    item.title = ErrorFeedback.text(key)
                    if selector == #selector(review) {
                        item.toolTip = reviewHelp
                    }
                }
            }
        }
        closeButtonView?.title = ErrorFeedback.text("Close")
        if let secondaryBtn = fallbackActionButton {
            if applyLayoutDirection {
                secondaryBtn.userInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
            }
            if let key = fallbackActionTitleKey {
                secondaryBtn.title = ErrorFeedback.text(key)
            }
        }
        refreshAdditionalLocalization?()
        updatePreferredScrollHeight()
        needsLayout = true
    }
    convenience init(incident: ErrorIncident, guidance: String? = nil, recoveryTitle: String? = nil, recovery: (() -> Void)? = nil, onDismiss: (() -> Void)? = nil, attemptSequence: UInt64 = 0) {
        self.init(draft: IncidentDraft(incident), guidance: guidance, recoveryTitle: recoveryTitle, recovery: recovery, dismissesOnRecovery: true, onDismiss: onDismiss, attemptSequence: attemptSequence)
    }
    required init?(coder: NSCoder) { nil }
    private func updatePreferredScrollHeight() {
        flippedDocumentView.layoutSubtreeIfNeeded()
        var desired = max(44, ceil(contentStack.fittingSize.height + 24))
        if let parent = superview, parent.bounds.height > 0 {
            let extraInset = CGFloat(Self.bottomInsets.object(forKey: parent)?.doubleValue ?? 0)
            let maxAvailable = max(44, floor(parent.bounds.height - (24 + extraInset)))
            desired = min(desired, maxAvailable)
        }
        if let pref = preferredScrollHeightConstraint, abs(pref.constant - desired) > 0.5 {
            pref.constant = desired
        }
    }
    override func layout() {
        let orientation: NSUserInterfaceLayoutOrientation = bounds.width < 660 ? .vertical : .horizontal
        if buttonStack?.orientation != orientation { buttonStack?.orientation = orientation; buttonStack?.alignment = orientation == .vertical ? .leading : .centerY }
        super.layout()
        updatePreferredScrollHeight()
        super.layout()
    }
    @objc private func recover() {
        performRecoveryAction()
    }

    internal func performRecoveryForTesting() {
        recover()
    }

    internal func addSecondaryActionButton(titleKey: String, action: @escaping () -> Void) {
        let btn = ErrorActionButton(title: ErrorFeedback.text(titleKey), action: action)
        btn.userInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
        buttonStack?.addArrangedSubview(btn)
        fallbackActionButton = btn
        fallbackActionTitleKey = titleKey
        updatePreferredScrollHeight()
        needsLayout = true
    }

    private func performRecoveryAction() {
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
    internal var feedbackControlHelpForTesting: (reportToolTip: String?, reportA11yHelp: String?, optionsToolTip: String?, optionsA11yHelp: String?, reviewMenuToolTip: String?) {
        let buttons = buttonStack?.arrangedSubviews ?? []
        let reportBtn = buttons.compactMap { $0 as? NSButton }.first { $0.action == #selector(report) }
        let optionsPopup = buttons.compactMap { $0 as? NSPopUpButton }.first
        let reviewItem = optionsPopup?.menu?.items.first { $0.action == #selector(review) }
        return (
            reportBtn?.toolTip,
            reportBtn?.accessibilityHelp(),
            optionsPopup?.toolTip,
            optionsPopup?.accessibilityHelp(),
            reviewItem?.toolTip
        )
    }
    private func makeHostBoundFailurePresenter(
        transport: ErrorFeedback.QuickLookFeedbackTransport? = nil
    ) -> (IncidentDraft, Bool) -> Bool {
        weak let hostView = superview
        let capturedToken = Self.documentToken(for: hostView)
        let flag = dismissalFlag
        return { failedDraft, unconfirmed in
            guard let hostView, !flag.dismissed else { return false }
            guard Self.documentToken(for: hostView) == capturedToken else { return false }
            let resolvedTransport = transport ?? failedDraft.lastFailedQuickLookTransport
            Self.fallback(in: hostView, draft: failedDraft, unconfirmed: unconfirmed, transport: resolvedTransport)
            return true
        }
    }

    private func makeHostBoundTrackingPendingPresenter(retireDirectLaunchFailure: Bool = false) -> (IncidentDraft) -> Void {
        weak let hostView = superview
        let capturedToken = Self.documentToken(for: hostView)
        let flag = dismissalFlag
        return { pendingDraft in
            guard let hostView, !flag.dismissed else { return }
            guard Self.documentToken(for: hostView) == capturedToken else { return }
            Self.trackingPendingWarning(
                in: hostView,
                draft: pendingDraft,
                retireDirectLaunchFailure: retireDirectLaunchFailure
            )
        }
    }

    private func makeHostBoundConfirmedHandler() -> (IncidentDraft) -> Void {
        weak let hostView = superview
        let capturedToken = Self.documentToken(for: hostView)
        let flag = dismissalFlag
        return { [weak self] _ in
            guard let self, self.isFallbackOverlay, !self.isTrackingPendingOverlay, let hostView, !flag.dismissed else { return }
            guard Self.documentToken(for: hostView) == capturedToken else { return }
            // Q34-07, Q35-03 & R62 Q-F14: Retire a failed-launch fallback overlay once a direct
            // retry confirms launch, while preserving unresolved preserved-conflict file recoveries
            // and never dismissing an unrelated reply-tracking retry warning overlay.
            if !self.preservedConflictEntries.isEmpty {
                return
            }
            self.removeFromSuperview()
        }
    }

    private func makeHostBoundReviewConfirmedHandler() -> ((IncidentDraft) -> Void)? {
        guard isFallbackOverlay,
              !isTrackingPendingOverlay,
              fallbackTransport == .hostReview || fallbackTransport == .hostDocumentReview else {
            return nil
        }
        weak let hostView = superview
        let capturedToken = Self.documentToken(for: hostView)
        let capturedIncidentID = draft.incident.id
        let flag = dismissalFlag
        return { [weak self] confirmedDraft in
            guard let self,
                  self.isFallbackOverlay,
                  !self.isTrackingPendingOverlay,
                  confirmedDraft.incident.id == capturedIncidentID,
                  let hostView,
                  !flag.dismissed,
                  Self.documentToken(for: hostView) == capturedToken else { return }
            self.onFallbackReviewConfirmed?()
        }
    }

    @objc private func report() {
        let onFailure = makeHostBoundFailurePresenter(transport: .directGitHub)
        let onTrackingPending = makeHostBoundTrackingPendingPresenter(retireDirectLaunchFailure: true)
        let onConfirmed = makeHostBoundConfirmedHandler()
        ErrorFeedback.report(draft, onDeliveryFailureHandled: onFailure, onTrackingPending: onTrackingPending, onConfirmed: onConfirmed)
    }
    @objc private func review() {
        let onFailure = makeHostBoundFailurePresenter(transport: .hostReview)
        let onTrackingPending = makeHostBoundTrackingPendingPresenter(retireDirectLaunchFailure: false)
        // Q35-03 & R43 F-09: Never pass `onConfirmed` from a GitHub-launch fallback or
        // reply-tracking warning overlay; ONLY confirm-update/dismiss a failed Review fallback
        // when its own Review Feedback retry succeeds for the same incident and document token.
        let onConfirmed = makeHostBoundReviewConfirmedHandler()
        ErrorFeedback.report(draft, review: true, onDeliveryFailureHandled: onFailure, onTrackingPending: onTrackingPending, onConfirmed: onConfirmed)
    }
    internal func triggerReportForTesting() { report() }
    internal func triggerReviewForTesting() { review() }
    internal func triggerCloseForTesting() { close() }
    @objc private func prepareMaterials() { ErrorFeedback.prepareMaterials(draft) }
    @objc private func openFollowUp() { ErrorFeedback.openFollowUp(draft.incident) }
    private func showFallback(_ draft: IncidentDraft, unconfirmed: Bool = false) {
        guard let parent = superview else { return }
        Self.fallback(in: parent, draft: draft, unconfirmed: unconfirmed)
    }
    static var saveReportDestinationProvider: (() -> URL?)?
    static var replacementConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
    static var saveReportFileWriterForTesting: ((String, URL) throws -> Void)?
    static var beforeSaveReportWriteHookForTesting: ((URL) -> Void)?
    static var saveReportPublicationQueue: DestinationPublicationQueue = .shared
    /// Optional testing hook overriding Finder reveal inspection for document handoff failures (Q22-35).
    static var revealInspectorForTesting: ((URL) -> DocumentFinderReveal.Inspection)?
    static var revealActivateViewerForTesting: (([URL]) -> Void)?
    static var revealOpenFolderForTesting: ((URL) -> Bool)?
    /// Optional testing hook overriding path-copy writes inside `attachDocumentHandoffFailure` (Q23-15).
    static var revealCopyTextWriterForTesting: ((String) -> Bool)?

    static func presentDetachedSaveReportFailure(
        draft: IncidentDraft,
        reportText: String,
        destination: URL,
        error: Error,
        copyWriter: @escaping (String) -> Bool = { text in
            if let override = copyReportWriter { return override(text) }
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(text, forType: .string)
        },
        destinationProvider: (() -> URL?)? = nil,
        fileWriter: ((String, URL) throws -> Void)? = nil,
        publicationQueue: DestinationPublicationQueue = .shared,
        detachedPresenterOverride: ((IncidentDraft, String, URL, Error, @escaping () -> Void) -> Void)? = nil
    ) {
        let retrySave: () -> Void = {
            let chosenURL: URL?
            if let provider = destinationProvider ?? saveReportDestinationProvider {
                chosenURL = provider()
            } else {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "FluxMarkdown-Report.txt"
                chosenURL = panel.runModal() == .OK ? panel.url : nil
            }
            guard let retryDest = chosenURL else { return }
            let customWriter = fileWriter ?? saveReportFileWriterForTesting
            let beforeHook = beforeSaveReportWriteHookForTesting
            let replaceConfirmProvider = replacementConfirmationProviderForTesting
            let ticket = publicationQueue.reserveTicket(for: retryDest)
            publicationQueue.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: retryDest) { isSuperseded, expectation, selfPubRev, done in
                guard !isSuperseded() else {
                    done(.superseded, nil)
                    return
                }
                let resolvedExp: DestinationExpectation
                switch publicationQueue.resolveEffectiveExpectationOffMain(
                    targetURL: retryDest,
                    expectation: expectation,
                    selfPublishedRevision: selfPubRev,
                    confirmationProvider: replaceConfirmProvider
                ) {
                case .success(let exp):
                    resolvedExp = exp
                case .failure(let resolveError):
                    if (resolveError as? CocoaError)?.code == .userCancelled {
                        done(.cancelled, nil)
                        return
                    }
                    done(.failed, nil)
                    DispatchQueue.main.async {
                        presentDetachedSaveReportFailure(
                            draft: draft,
                            reportText: reportText,
                            destination: retryDest,
                            error: resolveError,
                            copyWriter: copyWriter,
                            destinationProvider: destinationProvider,
                            fileWriter: fileWriter,
                            publicationQueue: publicationQueue,
                            detachedPresenterOverride: detachedPresenterOverride
                        )
                    }
                    return
                }
                guard !isSuperseded() else {
                    done(.superseded, nil)
                    return
                }
                let result = Result<BoundedFileReader.FileRevisionSnapshot?, Error> {
                    if resolvedExp == .captureTimedOut {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                    }
                    if let customWriter {
                        try customWriter(reportText, retryDest)
                        return PrivateFileWriter.lstatRevision(at: retryDest)
                    }
                    beforeHook?(retryDest)
                    return try PrivateFileWriter.writeAtomicWithExpectation(
                        Data(reportText.utf8),
                        to: retryDest,
                        expectation: resolvedExp,
                        selfPublishedRevision: selfPubRev
                    )
                }
                switch result {
                case .success(let rev):
                    done(.succeeded, rev)
                case .failure(let retryError):
                    done(.failed, nil)
                    DispatchQueue.main.async {
                        presentDetachedSaveReportFailure(
                            draft: draft,
                            reportText: reportText,
                            destination: retryDest,
                            error: retryError,
                            copyWriter: copyWriter,
                            destinationProvider: destinationProvider,
                            fileWriter: fileWriter,
                            publicationQueue: publicationQueue,
                            detachedPresenterOverride: detachedPresenterOverride
                        )
                    }
                }
            }
        }
        let attemptDetachedCopyOrManualFallback: () -> Void = {
            Self.performDetachedCopyWithManualFallback(
                reportText: reportText,
                copyWriter: copyWriter,
                retrySave: retrySave
            )
        }
        if let pubErr = error as? DestinationPublicationError,
           let preservedURL = pubErr.preservedConflictFileURL {
            let recovery = makePreservedConflictRecovery(
                preservedURL: preservedURL,
                isHidden: pubErr.isPreservedConflictHidden,
                defaultFilename: "Preserved-Copy.md",
                destinationProvider: destinationProvider ?? saveReportDestinationProvider,
                revealHandler: revealPreservedFileHandlerForTesting,
                hostWindow: nil
            )
            preservedConflictObserverForTesting?(preservedURL, pubErr.isPreservedConflictHidden, recovery.title, recovery.action)
            detachedConflictCopyActionObserverForTesting?(attemptDetachedCopyOrManualFallback)
            if let presenter = detachedPresenterOverride ?? detachedSaveFailurePresenterForTesting {
                presenter(draft, reportText, destination, error, recovery.action)
                return
            }
            guard !FeedbackPanelStyle.isRunningUnderXCTest else { return }
            let alert = NSAlert()
            alert.messageText = ErrorFeedback.text("Could not save the report.")
            alert.informativeText = ErrorFeedback.text(recovery.guidance)
            alert.addButton(withTitle: ErrorFeedback.text(recovery.title))
            alert.addButton(withTitle: ErrorFeedback.text("Save Report…"))
            alert.addButton(withTitle: ErrorFeedback.text("Copy Report"))
            alert.addButton(withTitle: ErrorFeedback.text("Close"))
            let resp = alert.runModal()
            if resp == .alertFirstButtonReturn {
                recovery.action()
            } else if resp == .alertSecondButtonReturn {
                retrySave()
            } else if resp == .alertThirdButtonReturn {
                // R61 Q-F10: Reuse the selectable-text + save fallback when pasteboard write fails.
                attemptDetachedCopyOrManualFallback()
            }
            return
        }
        if let presenter = detachedPresenterOverride ?? detachedSaveFailurePresenterForTesting {
            presenter(draft, reportText, destination, error, retrySave)
            return
        }
        guard !FeedbackPanelStyle.isRunningUnderXCTest else { return }
        let alert = NSAlert()
        alert.messageText = ErrorFeedback.text("Could not save the report.")
        alert.informativeText = ErrorFeedback.text("Choose another folder to save this report, or copy it to the clipboard instead.")
        alert.addButton(withTitle: ErrorFeedback.text("Save Report…"))
        alert.addButton(withTitle: ErrorFeedback.text("Copy Report"))
        alert.addButton(withTitle: ErrorFeedback.text("Close"))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            retrySave()
        } else if response == .alertSecondButtonReturn {
            attemptDetachedCopyOrManualFallback()
        }
    }

    /// Executes a detached Copy Report attempt and presents the selectable frozen text + Save
    /// Report fallback whenever the pasteboard write fails (shared across both ordinary and
    /// preserved-conflict detached dialogs — R61 Q-F10).
    internal static func performDetachedCopyWithManualFallback(
        reportText: String,
        copyWriter: (String) -> Bool,
        retrySave: @escaping () -> Void
    ) {
        if copyWriter(reportText) {
            return
        }
        if let presenter = detachedManualCopyFallbackPresenterForTesting {
            presenter(reportText, retrySave)
            return
        }
        guard !FeedbackPanelStyle.isRunningUnderXCTest else { return }
        let fallbackAlert = NSAlert()
        fallbackAlert.messageText = ErrorFeedback.text("Could not copy the report. Select the text or save it instead.")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 180))
        let textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.string = reportText
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        fallbackAlert.accessoryView = scroll
        fallbackAlert.addButton(withTitle: ErrorFeedback.text("Save Report…"))
        fallbackAlert.addButton(withTitle: ErrorFeedback.text("Close"))
        if fallbackAlert.runModal() == .alertFirstButtonReturn {
            retrySave()
        }
    }

    /// Optional testing observers for preserved-conflict report save recovery (R42 F-05, R61 Q-F10).
    static var preservedConflictObserverForTesting: ((URL, Bool, String, @escaping () -> Void) -> Void)?
    static var detachedConflictCopyActionObserverForTesting: ((@escaping () -> Void) -> Void)?
    static var detachedManualCopyFallbackPresenterForTesting: ((String, @escaping () -> Void) -> Void)?
    static var revealPreservedFileHandlerForTesting: ((URL) -> Void)?

    /// Builds a Reveal / Save Preserved Copy action backed by non-blocking streaming copy for a
    /// displaced concurrent file preserved during atomic replacement (R42 F-05, F-06, R43 Host F-01, F-08).
    /// Prevents overlapping saves and refuses re-consuming a hidden source already moved on success.
    static func makePreservedConflictRecovery(
        preservedURL: URL,
        isHidden: Bool,
        defaultFilename: String = "Preserved-Copy.md",
        allowedFileTypes: [String]? = nil,
        destinationProvider: (() -> URL?)? = nil,
        revealHandler: ((URL) -> Void)? = nil,
        hostWindow: NSWindow? = nil,
        onOutcome: ((Result<URL, Error>) -> Void)? = nil
    ) -> (title: String, guidance: String, action: () -> Void) {
        let title = isHidden ? "Save Preserved Copy…" : "Reveal Preserved Copy"
        let guidance = isHidden
            ? "Another save changed the destination during export. The other saved file was preserved locally in a hidden temporary file. Save a visible copy so you do not lose it."
            : "Another save changed the destination during export. The other saved file was preserved alongside it."
        let reveal = revealHandler ?? revealPreservedFileHandlerForTesting ?? { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        final class RecoveryGate {
            var isInFlight = false
            var consumedHiddenCopy = false
        }
        let gate = RecoveryGate()
        let action: () -> Void = {
            if !isHidden {
                reveal(preservedURL)
                onOutcome?(.success(preservedURL))
                return
            }
            guard !gate.isInFlight, !gate.consumedHiddenCopy else { return }
            gate.isInFlight = true
            let runAsyncSave: (URL) -> Void = { target in
                // R45 Host F-08: Register confirmed preserved-copy write with the quit gate before
                // dispatching async I/O so quitting waits for relocation/streaming to settle.
                let writeTicket = DestinationPublicationQueue.shared.beginExternalConfirmedWrite()
                PrivateFileWriter.savePreservedConflictFileAsync(from: preservedURL, to: target) { result in
                    gate.isInFlight = false
                    switch result {
                    case .success:
                        gate.consumedHiddenCopy = true
                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: true)
                        onOutcome?(.success(target))
                    case .failure(let error):
                        reveal(preservedURL)
                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: false)
                        onOutcome?(.failure(error))
                    }
                }
            }
            if let destinationProvider {
                guard let target = destinationProvider() else {
                    gate.isInFlight = false
                    return
                }
                runAsyncSave(target)
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = defaultFilename
            if let allowedFileTypes, !allowedFileTypes.isEmpty {
                panel.allowedFileTypes = allowedFileTypes
            }
            if let hostWindow, hostWindow.isVisible {
                panel.beginSheetModal(for: hostWindow) { response in
                    guard response == .OK, let target = panel.url else {
                        gate.isInFlight = false
                        return
                    }
                    runAsyncSave(target)
                }
                return
            }
            guard panel.runModal() == .OK, let target = panel.url else {
                gate.isInFlight = false
                return
            }
            runAsyncSave(target)
        }
        return (title, guidance, action)
    }

    /// Non-destructive inline notice surfaced when GitHub opened successfully from a one-click
    /// report, yet automatic reply-tracking marker registration failed or timed out (Q23-17).
    static func trackingPendingWarning(
        in view: NSView,
        draft: IncidentDraft,
        retireDirectLaunchFailure: Bool = false
    ) {
        let statusKey = "GitHub opened, but automatic reply tracking could not be registered right now. Open My Feedback in FluxMarkdown to track this report."
        let status = NSTextField(wrappingLabelWithString: ErrorFeedback.text(statusKey))
        weak var mountedNotice: IncidentNotice?
        weak var weakView = view
        let capturedToken = Self.documentToken(for: view)

        let notice = IncidentNotice(draft: draft, recoveryTitle: "Try Again", recovery: {
            // Retry ONLY reply-tracking marker persistence without ever launching a second GitHub
            // browser form, even after broker restart or TTL expiry (Q24-12).
            ErrorFeedback.retryReplyTracking(
                draft,
                onTrackingPending: { _ in
                    guard let hostView = weakView, Self.documentToken(for: hostView) == capturedToken else { return }
                    status.stringValue = ErrorFeedback.text(statusKey)
                },
                onConfirmed: { _ in
                    guard let hostView = weakView, Self.documentToken(for: hostView) == capturedToken else { return }
                    mountedNotice?.removeFromSuperview()
                }
            )
        }, dismissesOnRecovery: false, isFallbackOverlay: true, isTrackingPendingOverlay: true)
        mountedNotice = notice

        let openFollowUpBtn = ErrorActionButton(title: ErrorFeedback.text("Open My Feedback")) {
            ErrorFeedback.openFollowUp(draft.incident)
        }
        let dir: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
        status.userInterfaceLayoutDirection = dir
        openFollowUpBtn.userInterfaceLayoutDirection = dir
        notice.buttonStack?.addArrangedSubview(openFollowUpBtn)
        notice.fallbackActionButton = openFollowUpBtn
        notice.fallbackActionTitleKey = "Open My Feedback"
        notice.refreshAdditionalLocalization = { [weak notice, weak status] in
            let currentDir: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
            status?.userInterfaceLayoutDirection = currentDir
            status?.stringValue = ErrorFeedback.text(statusKey)
            if let actionBtn = notice?.fallbackActionButton {
                actionBtn.userInterfaceLayoutDirection = currentDir
                if let key = notice?.fallbackActionTitleKey {
                    actionBtn.title = ErrorFeedback.text(key)
                }
            }
        }

        notice.contentStack.insertArrangedSubview(status, at: 0)
        status.widthAnchor.constraint(equalTo: notice.contentStack.widthAnchor).isActive = true
        notice.updatePreferredScrollHeight()
        mount(notice, in: view, preserveOtherKinds: true, retireDirectLaunchFailure: retireDirectLaunchFailure)
    }

    /// Returns the localized fallback status key distinguishing direct GitHub browser launches
    /// from FluxMarkdown review window handoffs, and definite failures from unconfirmed timeouts (QS-11).
    static func fallbackStatusKey(
        transport: ErrorFeedback.QuickLookFeedbackTransport,
        unconfirmed: Bool,
        isQuickLookFallback: Bool = true
    ) -> String {
        switch transport {
        case .directGitHub:
            if unconfirmed {
                return "Could not confirm opening the feedback page in time. If the GitHub page did not open in your browser, copy the report or try again."
            }
            return isQuickLookFallback
                ? "The feedback page could not be opened. Copy the report, then use Help → Report an Issue in FluxMarkdown."
                : "The feedback page could not be opened. Copy or save this report and try again later."
        case .hostReview, .hostDocumentReview, .hostMaterials, .hostFollowUp:
            if unconfirmed {
                return "FluxMarkdown did not confirm opening this report in time. If the report window did not open, copy the report or try again."
            }
            return "Could not open FluxMarkdown to review this report. Copy the report, then use Help → Report an Issue in FluxMarkdown."
        }
    }

    static func fallback(
        in view: NSView,
        draft: IncidentDraft,
        unconfirmed: Bool = false,
        transport: ErrorFeedback.QuickLookFeedbackTransport? = nil
    ) {
        let resolvedTransport = transport ?? draft.lastFailedQuickLookTransport
        let initialStatusKey = Self.fallbackStatusKey(
            transport: resolvedTransport,
            unconfirmed: unconfirmed,
            isQuickLookFallback: true
        )
        var currentStatusKey = initialStatusKey
        let status = NSTextField(wrappingLabelWithString: ErrorFeedback.text(initialStatusKey))
        var selectableBox: NSScrollView?
        var selectableTextView: NSTextView?
        var saveButton: NSButton?
        weak var mountedNotice: IncidentNotice?
        weak var weakView = view
        let capturedToken = Self.documentToken(for: view)
        let canSaveDirectly = !ErrorFeedback.isQuickLookProcess || saveReportDestinationProvider != nil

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
                currentStatusKey = "Report copied."
                status.stringValue = ErrorFeedback.text(currentStatusKey)
            } else {
                currentStatusKey = canSaveDirectly
                    ? "Could not copy the report. Select the text or save it instead."
                    : "Could not copy the report. Select the text below or choose Review Feedback."
                status.stringValue = ErrorFeedback.text(currentStatusKey)
                // Refresh existing selectable text on repeated rejection or draft edits (H10).
                if let existingTextView = selectableTextView {
                    existingTextView.string = reportText
                } else if let stack = mountedNotice?.contentStack, selectableBox == nil {
                    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 84))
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
                    scroll.heightAnchor.constraint(equalToConstant: 84).isActive = true
                    let direction: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
                    scroll.userInterfaceLayoutDirection = direction
                    textView.userInterfaceLayoutDirection = direction
                    stack.addArrangedSubview(scroll)
                    scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                    selectableBox = scroll
                    selectableTextView = textView
                    mountedNotice?.fallbackSelectableBox = scroll
                    mountedNotice?.fallbackSelectableTextView = textView

                    // In the sandboxed Quick Look extension (which holds read-only user-selected
                    // file access and cannot write arbitrary folders; Q22-41), route saving through
                    // the host app rather than assuming undeclared extension write access, unless a
                    // test destination provider is injected.
                    if saveButton == nil {
                        let btn: ErrorActionButton
                        let actionTitleKey: String
                        if canSaveDirectly {
                            actionTitleKey = "Save Report…"
                            btn = ErrorActionButton(title: ErrorFeedback.text(actionTitleKey)) {
                                // Evaluate the latest draft.finalReportText lazily at Save activation so removed notes
                                // or excluded diagnostics are never written from a stale first copy attempt (H10, H5-11).
                                let latestReport = draft.finalReportText
                                let writtenBytes = Data(latestReport.utf8)
                                selectableTextView?.string = latestReport
                                let destination: URL?
                                if let provider = saveReportDestinationProvider {
                                    destination = provider()
                                } else {
                                    let panel = NSSavePanel()
                                    panel.nameFieldStringValue = "FluxMarkdown-Report.txt"
                                    destination = panel.runModal() == .OK ? panel.url : nil
                                }
                                if let destination, let activeNotice = mountedNotice {
                                    activeNotice.saveReportAttemptID &+= 1
                                    let attemptID = activeNotice.saveReportAttemptID
                                    let customWriter = saveReportFileWriterForTesting
                                    let beforeHook = beforeSaveReportWriteHookForTesting
                                    let replaceConfirmProvider = replacementConfirmationProviderForTesting
                                    let pubQueue = saveReportPublicationQueue
                                    let destProvider = saveReportDestinationProvider
                                    weak let noticeWindow = activeNotice.window
                                    let ticket = pubQueue.reserveTicket(for: destination)
                                    pubQueue.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: destination) { [weak mountedNotice, weak status, weak noticeWindow] isSuperseded, expectation, selfPubRev, done in
                                        guard !isSuperseded() else {
                                            done(.superseded, nil)
                                            return
                                        }
                                        let resolvedExp: DestinationExpectation
                                        switch pubQueue.resolveEffectiveExpectationOffMain(
                                            targetURL: destination,
                                            expectation: expectation,
                                            selfPublishedRevision: selfPubRev,
                                            hostWindow: noticeWindow,
                                            confirmationProvider: replaceConfirmProvider
                                        ) {
                                        case .success(let exp):
                                            resolvedExp = exp
                                        case .failure(let resolveError):
                                            if (resolveError as? CocoaError)?.code == .userCancelled {
                                                done(.cancelled, nil)
                                                return
                                            }
                                            done(.failed, nil)
                                            DispatchQueue.main.async {
                                                let noticeActiveForAttempt = mountedNotice != nil
                                                    && mountedNotice?.superview != nil
                                                    && mountedNotice?.draft === draft
                                                    && mountedNotice?.saveReportAttemptID == attemptID
                                                if noticeActiveForAttempt {
                                                    currentStatusKey = "Could not save the report."
                                                    status?.stringValue = ErrorFeedback.text(currentStatusKey)
                                                } else {
                                                    Self.presentDetachedSaveReportFailure(
                                                        draft: draft,
                                                        reportText: latestReport,
                                                        destination: destination,
                                                        error: resolveError,
                                                        destinationProvider: destProvider,
                                                        fileWriter: customWriter,
                                                        publicationQueue: pubQueue
                                                    )
                                                }
                                            }
                                            return
                                        }
                                        guard !isSuperseded() else {
                                            done(.superseded, nil)
                                            return
                                        }
                                        let writeResult = Result<BoundedFileReader.FileRevisionSnapshot?, Error> {
                                            if resolvedExp == .captureTimedOut {
                                                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                                            }
                                            if let customWriter {
                                                try customWriter(latestReport, destination)
                                                return PrivateFileWriter.lstatRevision(at: destination)
                                            }
                                            beforeHook?(destination)
                                            return try PrivateFileWriter.writeAtomicWithExpectation(
                                                writtenBytes,
                                                to: destination,
                                                expectation: resolvedExp,
                                                selfPublishedRevision: selfPubRev
                                            )
                                        }
                                        switch writeResult {
                                        case .success(let rev):
                                            done(.succeeded, rev)
                                        case .failure:
                                            done(.failed, nil)
                                        }
                                        DispatchQueue.main.async {
                                            let noticeActiveForAttempt = mountedNotice != nil
                                                && mountedNotice?.superview != nil
                                                && mountedNotice?.draft === draft
                                                && mountedNotice?.saveReportAttemptID == attemptID
                                            switch writeResult {
                                            case .success:
                                                if noticeActiveForAttempt {
                                                    // Compare exact bytes against live draft so saving an older
                                                    // snapshot after concurrent edits is reported accurately (Q22-56).
                                                    if Data(draft.finalReportText.utf8) == writtenBytes {
                                                        currentStatusKey = "Report saved."
                                                    } else {
                                                        currentStatusKey = "Previous report snapshot saved. Current edits are not in that file."
                                                    }
                                                    status?.stringValue = ErrorFeedback.text(currentStatusKey)
                                                }
                                            case .failure(let writeError):
                                                if noticeActiveForAttempt {
                                                    if let pubErr = writeError as? DestinationPublicationError,
                                                       let preservedURL = pubErr.preservedConflictFileURL {
                                                        // R42 F-05, R62 Q-F12 & Q-F13: Give each unresolved preserved file
                                                        // its own independent recovery button & ID so later failures or
                                                        // out-of-order rescues never drop another file's action, and report
                                                        // "Preserved copy saved." (updating `currentStatusKey`) without
                                                        // misclaiming "Report saved." or overwriting a newer report error.
                                                        let recoveryID = UUID()
                                                        let recovery = Self.makePreservedConflictRecovery(
                                                            preservedURL: preservedURL,
                                                            isHidden: pubErr.isPreservedConflictHidden,
                                                            defaultFilename: "Preserved-Copy.md",
                                                            destinationProvider: destProvider,
                                                            revealHandler: Self.revealPreservedFileHandlerForTesting,
                                                            hostWindow: mountedNotice?.window,
                                                            onOutcome: { [weak mountedNotice, weak status] outcome in
                                                                guard case .success = outcome, pubErr.isPreservedConflictHidden else { return }
                                                                if let activeNotice = mountedNotice,
                                                                   let idx = activeNotice.preservedConflictEntries.firstIndex(where: { $0.id == recoveryID }) {
                                                                    let removed = activeNotice.preservedConflictEntries.remove(at: idx)
                                                                    activeNotice.buttonStack?.removeArrangedSubview(removed.button)
                                                                    removed.button.removeFromSuperview()
                                                                    if activeNotice.saveReportAttemptID == attemptID {
                                                                        currentStatusKey = "Preserved copy saved."
                                                                        status?.stringValue = ErrorFeedback.text(currentStatusKey)
                                                                    }
                                                                    activeNotice.updatePreferredScrollHeight()
                                                                    activeNotice.needsLayout = true
                                                                }
                                                            }
                                                        )
                                                        Self.preservedConflictObserverForTesting?(
                                                            preservedURL,
                                                            pubErr.isPreservedConflictHidden,
                                                            recovery.title,
                                                            recovery.action
                                                        )
                                                        currentStatusKey = recovery.guidance
                                                        status?.stringValue = ErrorFeedback.text(currentStatusKey)
                                                        let rescueBtn = ErrorActionButton(title: ErrorFeedback.text(recovery.title)) {
                                                            recovery.action()
                                                        }
                                                        rescueBtn.userInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
                                                        mountedNotice?.preservedConflictEntries.append(
                                                            FallbackPreservedConflictEntry(
                                                                id: recoveryID,
                                                                button: rescueBtn,
                                                                titleKey: recovery.title,
                                                                preservedURL: preservedURL,
                                                                attemptID: attemptID
                                                            )
                                                        )
                                                        mountedNotice?.buttonStack?.addArrangedSubview(rescueBtn)
                                                        mountedNotice?.updatePreferredScrollHeight()
                                                        mountedNotice?.needsLayout = true
                                                    } else {
                                                        currentStatusKey = "Could not save the report."
                                                        status?.stringValue = ErrorFeedback.text(currentStatusKey)
                                                    }
                                                } else {
                                                    // Confirmed report save failed after notice dismissal or after starting
                                                    // another Save to a different destination: route to recoverable Copy/Save As (Q14-11).
                                                    Self.presentDetachedSaveReportFailure(
                                                        draft: draft,
                                                        reportText: latestReport,
                                                        destination: destination,
                                                        error: writeError,
                                                        destinationProvider: destProvider,
                                                        fileWriter: customWriter,
                                                        publicationQueue: pubQueue
                                                    )
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        } else {
                            actionTitleKey = "Review Feedback…"
                            btn = ErrorActionButton(title: ErrorFeedback.text(actionTitleKey)) {
                                // Refresh selectable text and handle Review Feedback failures/timeouts
                                // on this same fallback overlay bound to the originating document token (Q24-13).
                                selectableTextView?.string = draft.finalReportText
                                ErrorFeedback.report(
                                    draft,
                                    review: true,
                                    onDeliveryFailureHandled: { _, reviewUnconfirmed in
                                        guard let hostView = weakView,
                                              Self.documentToken(for: hostView) == capturedToken,
                                              mountedNotice?.superview != nil else { return false }
                                        currentStatusKey = reviewUnconfirmed
                                            ? "FluxMarkdown did not confirm opening this report in time. If the review window did not open, select the text below to copy it manually."
                                            : "Could not open FluxMarkdown to review this report. Select the text below to copy it manually."
                                        status.stringValue = ErrorFeedback.text(currentStatusKey)
                                        selectableTextView?.string = draft.finalReportText
                                        return true
                                    },
                                    onConfirmed: { _ in
                                        guard let hostView = weakView,
                                              Self.documentToken(for: hostView) == capturedToken,
                                              mountedNotice?.superview != nil else { return }
                                        currentStatusKey = "Opened FluxMarkdown to review this report."
                                        status.stringValue = ErrorFeedback.text(currentStatusKey)
                                    }
                                )
                            }
                        }
                        btn.userInterfaceLayoutDirection = direction
                        mountedNotice?.buttonStack?.addArrangedSubview(btn)
                        mountedNotice?.fallbackActionButton = btn
                        mountedNotice?.fallbackActionTitleKey = actionTitleKey
                        saveButton = btn
                    }
                    mountedNotice?.updatePreferredScrollHeight()
                    mountedNotice?.needsLayout = true
                }
            }
        }, dismissesOnRecovery: false, isFallbackOverlay: true)
        mountedNotice = notice
        notice.fallbackTransport = resolvedTransport
        notice.onFallbackReviewConfirmed = { [weak notice, weak status] in
            guard let notice, notice.superview != nil else { return }
            if selectableBox == nil {
                notice.removeFromSuperview()
            } else {
                currentStatusKey = "Opened FluxMarkdown to review this report."
                status?.stringValue = ErrorFeedback.text(currentStatusKey)
            }
        }
        status.userInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
        notice.refreshAdditionalLocalization = { [weak notice, weak status] in
            let dir: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
            status?.userInterfaceLayoutDirection = dir
            status?.stringValue = ErrorFeedback.text(currentStatusKey)
            notice?.fallbackSelectableBox?.userInterfaceLayoutDirection = dir
            notice?.fallbackSelectableTextView?.userInterfaceLayoutDirection = dir
            if let actionBtn = notice?.fallbackActionButton {
                actionBtn.userInterfaceLayoutDirection = dir
                if let key = notice?.fallbackActionTitleKey {
                    actionBtn.title = ErrorFeedback.text(key)
                }
            }
            if let entries = notice?.preservedConflictEntries {
                for entry in entries {
                    entry.button.userInterfaceLayoutDirection = dir
                    entry.button.title = ErrorFeedback.text(entry.titleKey)
                }
            }
        }

        notice.contentStack.insertArrangedSubview(status, at: 0)
        status.widthAnchor.constraint(equalTo: notice.contentStack.widthAnchor).isActive = true
        notice.updatePreferredScrollHeight()
        // Keep the original unresolved notice hidden underneath the temporary feedback fallback
        // so copying, saving, or dismissing fallback restores the original recovery action and incident ID (Q8-07).
        mount(notice, in: view, preserveOtherKinds: true)
    }

    private static var suppressedVisibilityHostDepth: [ObjectIdentifier: Int] = [:]

    override func removeFromSuperview() {
        let parent = superview
        super.removeFromSuperview()
        // When a transient notice (e.g. link error or feedback fallback) closes or is removed,
        // restore the most recent unresolved hidden notice so ongoing errors remain actionable (H5-06, Q8-07).
        // Suppress intermediate notifications while `mount(_:in:preserveOtherKinds:)` is atomically
        // replacing a notice so observers never see a transient zero-notice gap (Q15-01).
        if let parent, Self.suppressedVisibilityHostDepth[ObjectIdentifier(parent), default: 0] == 0 {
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

    private static func isSameNoticeGroup(_ lhs: IncidentNotice, _ rhs: IncidentNotice) -> Bool {
        if lhs.noticeGroupKey != nil || rhs.noticeGroupKey != nil {
            return lhs.noticeGroupKey == rhs.noticeGroupKey
        }
        if lhs.failureKind == rhs.failureKind { return true }
        let limitGroup: Set<FailureKind> = [.previewLimit, .previewLimitBeyondApp]
        return limitGroup.contains(lhs.failureKind) && limitGroup.contains(rhs.failureKind)
    }

    private static func mount(
        _ notice: IncidentNotice,
        in view: NSView,
        preserveOtherKinds: Bool,
        retireDirectLaunchFailure: Bool = false
    ) {
        let hostKey = ObjectIdentifier(view)
        suppressedVisibilityHostDepth[hostKey, default: 0] += 1
        defer {
            let nextDepth = suppressedVisibilityHostDepth[hostKey, default: 1] - 1
            if nextDepth <= 0 {
                suppressedVisibilityHostDepth.removeValue(forKey: hostKey)
            } else {
                suppressedVisibilityHostDepth[hostKey] = nextDepth
            }
            if suppressedVisibilityHostDepth[hostKey, default: 0] == 0 {
                NotificationCenter.default.post(name: Self.didChangeVisibilityNotification, object: view)
            }
        }
        let existing = view.subviews.compactMap { $0 as? IncidentNotice }
        var keepNewerOnTop = false
        if notice.isTrackingPendingOverlay {
            // R40 F-13: Track pending reply-registration overlays independently by incident so
            // unrelated fallbacks (e.g. a failed Review handoff) never wipe the marker-only retry.
            for old in existing where old.isTrackingPendingOverlay && old.draft.incident.id == notice.draft.incident.id {
                old.removeFromSuperview()
            }
            // R44 F-05: When direct GitHub browser launch succeeded with reply tracking pending,
            // retire only the obsolete direct-launch failure fallback for the SAME incident so
            // confirming tracking never resurfaces "could not be opened", while keeping independent
            // Review fallbacks and other incident IDs intact.
            if retireDirectLaunchFailure {
                for old in existing where old.isFallbackOverlay
                    && !old.isTrackingPendingOverlay
                    && old.fallbackTransport == .directGitHub
                    && old.draft.incident.id == notice.draft.incident.id {
                    old.removeFromSuperview()
                }
            }
            for prior in view.subviews.compactMap({ $0 as? IncidentNotice }) {
                prior.isHidden = true
            }
        } else if notice.isFallbackOverlay {
            // R42 F-16: Replace only fallbacks belonging to the SAME incident so two concurrent
            // failed reports keep both copy fallbacks reachable in a bounded LIFO stack (cap 4).
            for old in existing where old.isFallbackOverlay && !old.isTrackingPendingOverlay && old.draft.incident.id == notice.draft.incident.id {
                old.removeFromSuperview()
            }
            let remainingFallbacks = view.subviews
                .compactMap { $0 as? IncidentNotice }
                .filter { $0.isFallbackOverlay && !$0.isTrackingPendingOverlay }
            if remainingFallbacks.count >= 4 {
                for excess in remainingFallbacks.prefix(remainingFallbacks.count - 3) {
                    excess.removeFromSuperview()
                }
            }
            for prior in view.subviews.compactMap({ $0 as? IncidentNotice }) {
                prior.isHidden = true
            }
        } else if preserveOtherKinds {
            let hasNewerSameGroup = notice.attemptSequence > 0 && existing.contains {
                !$0.isFallbackOverlay
                    && isSameNoticeGroup($0, notice)
                    && $0.attemptSequence > notice.attemptSequence
            }
            if hasNewerSameGroup {
                // An older export attempt failed after a newer same-kind attempt already failed:
                // keep the newer notice on top while retaining this failed snapshot underneath (H9-12).
                keepNewerOnTop = true
            } else {
                for old in existing where !old.isFallbackOverlay && isSameNoticeGroup(old, notice) {
                    old.removeFromSuperview()
                }
            }
            var remaining = view.subviews.compactMap { $0 as? IncidentNotice }
            while remaining.count >= 4 {
                // R44 Host F-07: Never silently evict an unresolved preserved-conflict recovery
                // notice when capping ordinary inline notices at 4.
                if let evictIdx = remaining.firstIndex(where: { !($0.noticeGroupKey?.hasPrefix("preserved-conflict-") ?? false) }) {
                    let oldest = remaining.remove(at: evictIdx)
                    oldest.removeFromSuperview()
                } else {
                    break
                }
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
            notice.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: 12),
            bottom,
        ])
        notice.updatePreferredScrollHeight()
    }

    @objc private func close() {
        dismissalFlag.dismissed = true
        onDismiss?()
        removeFromSuperview()
    }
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
        attemptSequence: UInt64 = 0,
        noticeGroupKey: String? = nil,
        relabelsAsExportAgainOnSameFileReload: Bool = false
    ) -> IncidentNotice {
        let notice = IncidentNotice(
            draft: IncidentDraft(incident),
            guidance: guidance,
            recoveryTitle: recoveryTitle,
            recovery: recovery,
            dismissesOnRecovery: dismissesOnRecovery,
            onDismiss: onDismiss,
            attemptSequence: attemptSequence,
            noticeGroupKey: noticeGroupKey,
            relabelsAsExportAgainOnSameFileReload: relabelsAsExportAgainOnSameFileReload
        )
        mount(notice, in: view, preserveOtherKinds: preserveOtherKinds)
        return notice
    }

    /// Dedicated failure notice when handing a document off to FluxMarkdown fails or times out
    /// without confirmation in Quick Look (S5-31, S2-12, Q18-14), preserving the original
    /// incident's Report action and offering Reveal in Finder without falsely claiming definitive
    /// refusal on unconfirmed timeouts or blaming file size for non-oversized failures.
    @discardableResult
    static func attachDocumentHandoffFailure(
        to view: NSView,
        incident: ErrorIncident,
        fileURL: URL?,
        isOversized: Bool = false,
        unconfirmed: Bool = false,
        retryOpen: (() -> Void)? = nil
    ) -> IncidentNotice {
        let guidance: String
        let recoveryTitle: String?
        let recovery: (() -> Void)?
        final class HandoffRevealState {
            weak var notice: IncidentNotice?
            var attempt: UInt64 = 0
        }
        let revealState = HandoffRevealState()
        if let fileURL {
            guidance = isOversized
                ? PreviewLimitNotice.revealGuidance
                : unconfirmed
                    ? "FluxMarkdown did not confirm opening this document in time. If the window does not appear, reveal the file in Finder to open it manually."
                    : "Could not open this document in FluxMarkdown. Reveal it in Finder to open it manually."
            recoveryTitle = PreviewLimitNotice.revealTitle
            let capturedToken = Self.documentToken(for: view)
            weak var weakView = view
            recovery = {
                // R44 F-06: Bind Reveal in Finder inspection and completion to the originating
                // `open-document` notice, its active attempt counter, and the host document token
                // so closing or replacing the notice cancels Finder activation and late errors,
                // while `.revealed` removes this exact obsolete handoff notice.
                guard let hostView = weakView,
                      let originNotice = revealState.notice,
                      !originNotice.dismissalFlag.dismissed,
                      originNotice.superview === hostView,
                      Self.documentToken(for: hostView) == capturedToken else { return }
                revealState.attempt &+= 1
                let capturedAttempt = revealState.attempt
                let isRevealCurrent: () -> Bool = { [weak weakView] in
                    guard let hostView = weakView,
                          let activeNotice = revealState.notice,
                          !activeNotice.dismissalFlag.dismissed,
                          activeNotice.superview === hostView,
                          revealState.attempt == capturedAttempt else { return false }
                    return Self.documentToken(for: hostView) == capturedToken
                }
                // Use generation-bound asynchronous reveal with explicit missing-parent / copy-path /
                // selectable-text fallback instead of fire-and-forget activateFileViewerSelecting (Q22-35).
                let inspector = Self.revealInspectorForTesting ?? { DocumentFinderReveal.inspect($0) }
                let activate = Self.revealActivateViewerForTesting ?? { NSWorkspace.shared.activateFileViewerSelecting($0) }
                let openFolder = Self.revealOpenFolderForTesting ?? { NSWorkspace.shared.open($0) }
                let copyWriter = Self.revealCopyTextWriterForTesting
                let realPathWriter: (String) -> Bool = copyWriter ?? { SafePasteboard.write($0) }
                DocumentFinderReveal.revealAsync(
                    fileURL,
                    isCurrent: isRevealCurrent,
                    inspector: inspector,
                    activateFileViewer: activate
                ) { outcome in
                    guard isRevealCurrent(),
                          let hostView = weakView,
                          let activeNotice = revealState.notice else { return }
                    if outcome == .revealed {
                        activeNotice.removeFromSuperview()
                        return
                    }
                    guard let failure = DocumentFinderReveal.failurePresentation(
                        for: outcome,
                        originalURL: fileURL,
                        openFolder: openFolder,
                        onFolderOpenFailure: { failedURL in
                            guard let v = weakView, Self.documentToken(for: v) == capturedToken else { return }
                            let folderInc = ErrorFeedback.capture(.link, reason: .resourceUnavailable, stage: "reveal-finder", useCachedPreferences: true)
                            Self.attachCopyLinkFailure(
                                to: v,
                                incident: folderInc,
                                text: failedURL.path,
                                guidance: DocumentFinderReveal.finderGuidanceKey,
                                recoveryTitleKey: "Copy Document Path",
                                failureMessageKey: "Could not copy the document path. Select it below to copy manually.",
                                revealSelectableImmediately: false,
                                writer: realPathWriter
                            )
                        },
                        onCopyFailure: { failedURL in
                            guard let v = weakView, Self.documentToken(for: v) == capturedToken else { return }
                            // R41 F-13: Use `.copy` / `finder-copy-path` with path-specific guidance
                            // rather than `.fileRead` / `reveal-finder` ("Document could not be opened").
                            let copyInc = ErrorFeedback.capture(.copy, reason: .operationFailed, stage: "finder-copy-path", useCachedPreferences: true)
                            Self.attachCopyLinkFailure(
                                to: v,
                                incident: copyInc,
                                text: failedURL.path,
                                guidance: "Could not copy the document path. Select it below to copy manually.",
                                recoveryTitleKey: "Copy Document Path",
                                failureMessageKey: "Could not copy the document path. Select it below to copy manually.",
                                revealSelectableImmediately: true,
                                writer: realPathWriter
                            )
                        }
                    ) else { return }
                    let revealIncident = ErrorFeedback.capture(.fileRead, error: failure.error, reason: failure.reason, stage: "reveal-finder", useCachedPreferences: true)
                    let action: () -> Void
                    if failure.recoveryTitle == "Copy Document Path", let copyWriter {
                        action = {
                            guard let v = weakView, Self.documentToken(for: v) == capturedToken else { return }
                            if !copyWriter(fileURL.path) {
                                let copyInc = ErrorFeedback.capture(.copy, reason: .operationFailed, stage: "finder-copy-path", useCachedPreferences: true)
                                Self.attachCopyLinkFailure(
                                    to: v,
                                    incident: copyInc,
                                    text: fileURL.path,
                                    guidance: "Could not copy the document path. Select it below to copy manually.",
                                    recoveryTitleKey: "Copy Document Path",
                                    failureMessageKey: "Could not copy the document path. Select it below to copy manually.",
                                    revealSelectableImmediately: true,
                                    writer: copyWriter
                                )
                            }
                        }
                    } else {
                        action = failure.recoveryAction
                    }
                    Self.attach(
                        to: hostView,
                        incident: revealIncident,
                        guidance: failure.guidance,
                        recoveryTitle: failure.recoveryTitle,
                        recovery: action,
                        dismissesOnRecovery: false,
                        preserveOtherKinds: true
                    )
                }
            }
        } else {
            guidance = incident.guidance
            recoveryTitle = retryOpen != nil ? "Open in FluxMarkdown" : nil
            recovery = retryOpen
        }
        let attached = attach(
            to: view,
            incident: incident,
            guidance: guidance,
            recoveryTitle: recoveryTitle,
            recovery: recovery,
            dismissesOnRecovery: false,
            preserveOtherKinds: true,
            onDismiss: {
                revealState.attempt &+= 1
            },
            noticeGroupKey: "open-document"
        )
        revealState.notice = attached
        return attached
    }

    /// Attaches an inline destination-failure notice whose copy recovery checks pasteboard
    /// success and reveals a selectable link/path without removing the notice if copying fails (Q23-15).
    static func attachCopyLinkFailure(
        to view: NSView,
        incident: ErrorIncident,
        text: String,
        guidance: String? = nil,
        recoveryTitleKey: String = "Copy Link",
        failureMessageKey: String = "Could not copy the link. Select it below to copy manually.",
        revealSelectableImmediately: Bool = false,
        writer: @escaping (String) -> Bool = { SafePasteboard.write($0) }
    ) {
        weak var mountedNotice: IncidentNotice?
        var selectableField: NSTextField?
        var failureLabel: NSTextField?

        let revealSelectable: () -> Void = {
            guard let stack = mountedNotice?.contentStack, selectableField == nil else { return }
            let dir: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
            let shouldAddDuplicateLabel = (guidance != failureMessageKey)
            let label: NSTextField?
            if shouldAddDuplicateLabel {
                let l = NSTextField(wrappingLabelWithString: ErrorFeedback.text(failureMessageKey))
                l.font = .systemFont(ofSize: 11)
                l.textColor = .secondaryLabelColor
                l.userInterfaceLayoutDirection = dir
                stack.addArrangedSubview(l)
                l.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                label = l
            } else {
                label = nil
            }
            let field = NSTextField(wrappingLabelWithString: text)
            field.isSelectable = true
            field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            field.userInterfaceLayoutDirection = dir
            stack.addArrangedSubview(field)
            field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            mountedNotice?.updatePreferredScrollHeight()
            mountedNotice?.needsLayout = true
            failureLabel = label
            selectableField = field
        }

        let notice = IncidentNotice(draft: IncidentDraft(incident), guidance: guidance, recoveryTitle: recoveryTitleKey, recovery: {
            if writer(text) {
                mountedNotice?.removeFromSuperview()
                return
            }
            revealSelectable()
        }, dismissesOnRecovery: false)
        mountedNotice = notice
        if revealSelectableImmediately {
            revealSelectable()
        }
        notice.refreshAdditionalLocalization = {
            let dir: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
            failureLabel?.userInterfaceLayoutDirection = dir
            failureLabel?.stringValue = ErrorFeedback.text(failureMessageKey)
            selectableField?.userInterfaceLayoutDirection = dir
        }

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
        presentAlert: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
        onReport: ((ErrorIncident) -> Void)? = nil
    ) -> Bool {
        if writer(text) { return true }
        // Q30-19 & Q33-14: Capture one contextual copy incident and draft before the FIRST fallback
        // alert, and reuse `IncidentFeedbackControls.makeFallbackAccessory(address:draft:)` on both
        // attempts so disclosure, diagnostics opt-out, and optional review apply consistently.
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
            // Keep the selectable URL and the SAME captured draft (including any diagnostics toggle
            // or review edits from attempt 1) visible on a second failure.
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
        if firstResponse == .alertSecondButtonReturn {
            triggerReport()
        }
        return false
    }
}
