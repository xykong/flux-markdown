import AppKit

/// Native, persistent inline notice for failed WebViews and lightweight recovery banners.
final class IncidentNotice: NSView {
    static let didChangeVisibilityNotification = Notification.Name("FluxMarkdownIncidentNoticeVisibilityChanged")
    private static let bottomInsets = NSMapTable<NSView, NSNumber>.weakToStrongObjects()
    private static let documentTokens = NSMapTable<NSView, NSUUID>.weakToStrongObjects()

    var failureKind: FailureKind { draft.incident.kind }
    var incidentScope: UUID { draft.incident.scope }
    var hasRenderingBlocker: Bool { draft.incident.renderingBlocker != nil }
    let attemptSequence: UInt64
    let noticeGroupKey: String?
    let relabelsAsExportAgainOnSameFileReload: Bool
    let isFallbackOverlay: Bool
    let isTrackingPendingOverlay: Bool

    internal var draftForTesting: IncidentDraft { draft }
    internal var incidentForTesting: ErrorIncident { draft.incident }
    internal var contentStackForTesting: NSStackView { contentStack }
    internal var guidanceKeyForTesting: String? { guidanceKey }
    internal var recoveryTitleKeyForTesting: String? { recoveryTitleKey }
    internal var primaryRecoveryTitleForTesting: String? { recoveryButton?.title }

    private let draft: IncidentDraft
    private var guidanceKey: String?
    private var recoveryTitleKey: String?
    private let recovery: (() -> Void)?
    private let dismissesOnRecovery: Bool
    private let onDismiss: (() -> Void)?
    private let contentStack: NSStackView
    private let messageField: NSTextField
    private var buttonStack: NSStackView
    private var recoveryButton: NSButton?
    private let reportButton: NSButton
    private let optionsButton: NSPopUpButton
    private let closeButton: NSButton
    private var secondaryActions: [(button: NSButton, titleKey: String, action: () -> Void)] = []
    private var bottomConstraint: NSLayoutConstraint?
    private var dismissed = false
    var refreshAdditionalLocalization: (() -> Void)?

    static var copyReportWriter: ((String) -> Bool)?
    static var revealInspectorForTesting: ((URL) -> DocumentFinderReveal.Inspection)?
    static var revealActivateViewerForTesting: (([URL]) -> Void)?
    static var revealOpenFolderForTesting: ((URL) -> Bool)?
    static var revealCopyTextWriterForTesting: ((String) -> Bool)?
    static var preservedConflictObserverForTesting: ((URL, Bool, String, @escaping () -> Void) -> Void)?
    static var revealPreservedFileHandlerForTesting: ((URL) -> Void)?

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
        }
    }

    static func bottomInsetForTesting(for view: NSView) -> CGFloat {
        CGFloat(bottomInsets.object(forKey: view)?.doubleValue ?? 0)
    }

    static func hasVisibleNotice(in view: NSView) -> Bool {
        view.subviews.compactMap { $0 as? IncidentNotice }.contains { !$0.isHidden }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        }
    }

    convenience init(
        incident: ErrorIncident,
        guidance: String? = nil,
        recoveryTitle: String? = nil,
        recovery: (() -> Void)? = nil,
        dismissesOnRecovery: Bool = true,
        onDismiss: (() -> Void)? = nil,
        attemptSequence: UInt64 = 0,
        noticeGroupKey: String? = nil,
        relabelsAsExportAgainOnSameFileReload: Bool = false
    ) {
        self.init(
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
    }

    init(
        draft: IncidentDraft,
        guidance: String? = nil,
        recoveryTitle: String? = nil,
        recovery: (() -> Void)? = nil,
        dismissesOnRecovery: Bool = true,
        isFallbackOverlay: Bool = false,
        isTrackingPendingOverlay: Bool = false,
        onDismiss: (() -> Void)? = nil,
        attemptSequence: UInt64 = 0,
        noticeGroupKey: String? = nil,
        relabelsAsExportAgainOnSameFileReload: Bool = false
    ) {
        self.draft = draft
        self.guidanceKey = guidance
        self.recoveryTitleKey = recoveryTitle
        self.recovery = recovery
        self.dismissesOnRecovery = dismissesOnRecovery
        self.isFallbackOverlay = isFallbackOverlay
        self.isTrackingPendingOverlay = isTrackingPendingOverlay
        self.onDismiss = onDismiss
        self.attemptSequence = attemptSequence
        self.noticeGroupKey = noticeGroupKey
        self.relabelsAsExportAgainOnSameFileReload = relabelsAsExportAgainOnSameFileReload

        let msg = NSTextField(wrappingLabelWithString: ErrorFeedback.text(draft.incident.displayTitle) + ". " + ErrorFeedback.text(guidance ?? draft.incident.guidance))
        self.messageField = msg
        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        self.buttonStack = buttons
        let reportBtn = NSButton(title: ErrorFeedback.text("Report This Problem"), target: nil, action: nil)
        self.reportButton = reportBtn
        let optionsBtn = NSPopUpButton(frame: .zero, pullsDown: true)
        self.optionsButton = optionsBtn
        let closeBtn = NSButton(title: ErrorFeedback.text("Close"), target: nil, action: nil)
        self.closeButton = closeBtn
        let stack = NSStackView(views: [msg, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        self.contentStack = stack

        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(ErrorFeedback.text(draft.incident.displayTitle))
        wantsLayer = true
        layer?.cornerRadius = 8

        if let recoveryTitle, recovery != nil {
            let recBtn = NSButton(title: ErrorFeedback.text(recoveryTitle), target: self, action: #selector(recover))
            self.recoveryButton = recBtn
            buttons.addArrangedSubview(recBtn)
        }
        reportBtn.target = self
        reportBtn.action = #selector(report)
        let reportHelp = ErrorFeedback.reportActionHelp(includeDiagnostics: draft.includeDiagnostics)
        reportBtn.toolTip = reportHelp
        reportBtn.setAccessibilityHelp(reportHelp)
        buttons.addArrangedSubview(reportBtn)

        let optionsTitle = ErrorFeedback.text("Feedback Options")
        optionsBtn.addItem(withTitle: optionsTitle)
        optionsBtn.setAccessibilityLabel(optionsTitle)
        optionsBtn.toolTip = ErrorFeedback.disclosure
        optionsBtn.setAccessibilityHelp(ErrorFeedback.disclosure)
        for (title, action) in [
            ("Review Feedback…", #selector(review)),
            ("Attach Reproduction Materials…", #selector(prepareMaterials)),
            ("My Feedback", #selector(openFollowUp))
        ] {
            let item = NSMenuItem(title: ErrorFeedback.text(title), action: action, keyEquivalent: "")
            item.target = self
            optionsBtn.menu?.addItem(item)
        }
        buttons.addArrangedSubview(optionsBtn)

        closeBtn.target = self
        closeBtn.action = #selector(close)
        buttons.addArrangedSubview(closeBtn)

        addSubview(stack)
        msg.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func updateGuidanceKey(_ newKey: String?) {
        guidanceKey = newKey
        messageField.stringValue = ErrorFeedback.text(draft.incident.displayTitle) + ". " + ErrorFeedback.text(guidanceKey ?? draft.incident.guidance)
    }

    func updateRecoveryTitleKey(_ newKey: String?) {
        recoveryTitleKey = newKey
        if let newKey { recoveryButton?.title = ErrorFeedback.text(newKey) }
    }

    func refreshLocalization(applyLayoutDirection: Bool = true) {
        if applyLayoutDirection {
            let dir: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
            userInterfaceLayoutDirection = dir
            contentStack.userInterfaceLayoutDirection = dir
            buttonStack.userInterfaceLayoutDirection = dir
            messageField.userInterfaceLayoutDirection = dir
        }
        setAccessibilityLabel(ErrorFeedback.text(draft.incident.displayTitle))
        messageField.stringValue = ErrorFeedback.text(draft.incident.displayTitle) + ". " + ErrorFeedback.text(guidanceKey ?? draft.incident.guidance)
        if let recoveryTitleKey { recoveryButton?.title = ErrorFeedback.text(recoveryTitleKey) }
        reportButton.title = ErrorFeedback.text("Report This Problem")
        let reportHelp = ErrorFeedback.reportActionHelp(includeDiagnostics: draft.includeDiagnostics)
        reportButton.toolTip = reportHelp
        reportButton.setAccessibilityHelp(reportHelp)
        closeButton.title = ErrorFeedback.text("Close")
        for entry in secondaryActions { entry.button.title = ErrorFeedback.text(entry.titleKey) }
        refreshAdditionalLocalization?()
    }

    override func layout() {
        let orientation: NSUserInterfaceLayoutOrientation = bounds.width < 660 ? .vertical : .horizontal
        if buttonStack.orientation != orientation {
            buttonStack.orientation = orientation
            buttonStack.alignment = orientation == .vertical ? .leading : .centerY
        }
        super.layout()
    }

    internal func performPrimaryRecoveryForTesting() { recover() }
    internal func performRecoveryForTesting() { recover() }
    internal func triggerRecoveryForTesting() { recover() }
    internal func triggerReportForTesting() { report() }
    internal func triggerReviewForTesting() { review() }
    internal func triggerCloseForTesting() { close() }

    internal func addSecondaryActionButton(titleKey: String, action: @escaping () -> Void) {
        let btn = ErrorActionButton(title: ErrorFeedback.text(titleKey), action: action)
        secondaryActions.append((btn, titleKey, action))
        let insertIndex = max(0, buttonStack.arrangedSubviews.count - 1)
        buttonStack.insertArrangedSubview(btn, at: insertIndex)
    }

    internal var allTextFieldStringsForTesting: [String] {
        func collect(_ v: NSView) -> [String] {
            let own = (v as? NSTextField).map { [$0.stringValue] } ?? []
            return own + v.subviews.flatMap(collect)
        }
        return collect(self)
    }

    @objc private func recover() {
        if dismissesOnRecovery { removeFromSuperview() }
        recovery?()
    }

    @objc private func report() {
        ErrorFeedback.report(draft, onDeliveryFailure: { [weak self] failedDraft, unconfirmed in
            guard let self, let parent = self.superview else { return }
            Self.fallback(in: parent, draft: failedDraft, unconfirmed: unconfirmed)
        }, onTrackingPending: { [weak self] pendingDraft in
            guard let self, let parent = self.superview else { return }
            Self.trackingPendingWarning(in: parent, draft: pendingDraft)
        })
    }

    @objc private func review() {
        ErrorFeedback.report(draft, review: true, onDeliveryFailure: { [weak self] failedDraft, unconfirmed in
            guard let self, let parent = self.superview else { return }
            Self.fallback(in: parent, draft: failedDraft, unconfirmed: unconfirmed)
        })
    }

    @objc private func prepareMaterials() { ErrorFeedback.prepareMaterials(draft) }
    @objc private func openFollowUp() { ErrorFeedback.openFollowUp(draft.incident) }

    @objc private func close() {
        dismissed = true
        onDismiss?()
        removeFromSuperview()
    }

    private static var suppressedVisibilityHostDepth: [ObjectIdentifier: Int] = [:]

    override func removeFromSuperview() {
        let previousParent = superview
        super.removeFromSuperview()
        if let previousParent, Self.suppressedVisibilityHostDepth[ObjectIdentifier(previousParent), default: 0] == 0 {
            Self.revealTopNotice(in: previousParent)
            NotificationCenter.default.post(name: Self.didChangeVisibilityNotification, object: previousParent)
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

    private static func mount(_ notice: IncidentNotice, in view: NSView, preserveOtherKinds: Bool) {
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
                NotificationCenter.default.post(name: didChangeVisibilityNotification, object: view)
            }
        }
        let existing = view.subviews.compactMap { $0 as? IncidentNotice }
        var keepNewerOnTop = false
        if notice.isTrackingPendingOverlay {
            for old in existing where old.isTrackingPendingOverlay && old.draft.incident.id == notice.draft.incident.id {
                old.removeFromSuperview()
            }
            for prior in view.subviews.compactMap({ $0 as? IncidentNotice }) { prior.isHidden = true }
        } else if notice.isFallbackOverlay {
            for old in existing where old.isFallbackOverlay && !old.isTrackingPendingOverlay && old.draft.incident.id == notice.draft.incident.id {
                old.removeFromSuperview()
            }
            let remainingFallbacks = view.subviews.compactMap { $0 as? IncidentNotice }.filter { $0.isFallbackOverlay && !$0.isTrackingPendingOverlay }
            if remainingFallbacks.count >= 4 {
                for excess in remainingFallbacks.prefix(remainingFallbacks.count - 3) { excess.removeFromSuperview() }
            }
            for prior in view.subviews.compactMap({ $0 as? IncidentNotice }) { prior.isHidden = true }
        } else if preserveOtherKinds {
            let hasNewerSameGroup = notice.attemptSequence > 0 && existing.contains {
                !$0.isFallbackOverlay && isSameNoticeGroup($0, notice) && $0.attemptSequence > notice.attemptSequence
            }
            if hasNewerSameGroup {
                keepNewerOnTop = true
            } else {
                for old in existing where !old.isFallbackOverlay && isSameNoticeGroup(old, notice) {
                    old.removeFromSuperview()
                }
            }
            var remaining = view.subviews.compactMap { $0 as? IncidentNotice }
            while remaining.count >= 4 {
                if let evictIdx = remaining.firstIndex(where: { !($0.noticeGroupKey?.hasPrefix("preserved-conflict-") ?? false) }) {
                    remaining.remove(at: evictIdx).removeFromSuperview()
                } else {
                    break
                }
            }
            if !keepNewerOnTop {
                for prior in remaining { prior.isHidden = true }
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
        let inset = bottomInsetForTesting(for: view)
        let bottom = notice.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -(12 + inset))
        notice.bottomConstraint = bottom
        NSLayoutConstraint.activate([
            notice.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            notice.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            notice.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: 12),
            bottom
        ])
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

    static func fallback(in view: NSView, draft: IncidentDraft, unconfirmed: Bool = false) {
        let statusKey = unconfirmed
            ? "The feedback page launch could not be confirmed. Check your browser, or copy the report and use Help → Report an Issue in FluxMarkdown."
            : "The feedback page could not be opened. Copy the report, then use Help → Report an Issue in FluxMarkdown."
        let status = NSTextField(wrappingLabelWithString: ErrorFeedback.text(statusKey))
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        var selectableBox: NSScrollView?
        var selectableTextView: NSTextView?
        weak var mountedNotice: IncidentNotice?
        let notice = IncidentNotice(
            draft: draft,
            recoveryTitle: "Copy Report",
            recovery: {
                let reportText = draft.finalReportText
                let writer = copyReportWriter ?? { SafePasteboard.write($0) }
                if writer(reportText) {
                    status.stringValue = ErrorFeedback.text("Report copied.")
                } else {
                    status.stringValue = ErrorFeedback.text(
                        ErrorFeedback.isQuickLookProcess
                            ? "Could not copy the report. Select the text below or choose Review Feedback."
                            : "Could not copy the report. Select the text or save it instead."
                    )
                    if let existingTextView = selectableTextView {
                        existingTextView.string = reportText
                    } else if let stack = mountedNotice?.contentStack, selectableBox == nil {
                        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 84))
                        scroll.hasVerticalScroller = true
                        scroll.translatesAutoresizingMaskIntoConstraints = false
                        let textView = NSTextView(frame: scroll.bounds)
                        textView.isEditable = false
                        textView.isSelectable = true
                        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
                        textView.string = reportText
                        scroll.documentView = textView
                        scroll.heightAnchor.constraint(equalToConstant: 84).isActive = true
                        stack.addArrangedSubview(scroll)
                        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                        selectableBox = scroll
                        selectableTextView = textView
                        if !ErrorFeedback.isQuickLookProcess {
                            let saveBtn = ErrorActionButton(title: ErrorFeedback.text("Save Report…")) {
                                let panel = NSSavePanel()
                                panel.nameFieldStringValue = "FluxMarkdown-Report.txt"
                                guard panel.runModal() == .OK, let url = panel.url else { return }
                                do {
                                    try draft.finalReportText.write(to: url, atomically: true, encoding: .utf8)
                                    status.stringValue = ErrorFeedback.text("Report saved.")
                                } catch {
                                    status.stringValue = ErrorFeedback.text("Could not save the report.")
                                }
                            }
                            stack.addArrangedSubview(saveBtn)
                        }
                    }
                }
            },
            dismissesOnRecovery: false,
            isFallbackOverlay: true
        )
        mountedNotice = notice
        notice.contentStack.insertArrangedSubview(status, at: 0)
        status.widthAnchor.constraint(equalTo: notice.contentStack.widthAnchor).isActive = true
        mount(notice, in: view, preserveOtherKinds: true)
    }

    static func trackingPendingWarning(in view: NSView, draft: IncidentDraft, retireDirectLaunchFailure: Bool = false) {
        let statusKey = "GitHub opened, but automatic reply tracking could not be registered right now. Open My Feedback in FluxMarkdown to track this report."
        let notice = IncidentNotice(
            draft: draft,
            guidance: statusKey,
            recoveryTitle: "My Feedback",
            recovery: { ErrorFeedback.openFollowUp(draft.incident) },
            dismissesOnRecovery: false,
            isTrackingPendingOverlay: true,
            noticeGroupKey: "tracking-pending"
        )
        mount(notice, in: view, preserveOtherKinds: true)
    }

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
        var isInFlight = false
        var consumedHiddenCopy = false
        let action: () -> Void = {
            if !isHidden {
                reveal(preservedURL)
                onOutcome?(.success(preservedURL))
                return
            }
            guard !isInFlight, !consumedHiddenCopy else { return }
            isInFlight = true
            let runAsyncSave: (URL) -> Void = { target in
                let ticket = DestinationPublicationQueue.shared.beginExternalConfirmedWrite()
                PrivateFileWriter.savePreservedConflictFileAsync(from: preservedURL, to: target) { result in
                    isInFlight = false
                    switch result {
                    case .success:
                        consumedHiddenCopy = true
                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(ticket, succeeded: true)
                        onOutcome?(.success(target))
                    case .failure(let error):
                        reveal(preservedURL)
                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(ticket, succeeded: false)
                        onOutcome?(.failure(error))
                    }
                }
            }
            if let destinationProvider {
                guard let target = destinationProvider() else { isInFlight = false; return }
                runAsyncSave(target)
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = defaultFilename
            if let hostWindow, hostWindow.isVisible {
                panel.beginSheetModal(for: hostWindow) { response in
                    guard response == .OK, let target = panel.url else { isInFlight = false; return }
                    runAsyncSave(target)
                }
                return
            }
            guard panel.runModal() == .OK, let target = panel.url else { isInFlight = false; return }
            runAsyncSave(target)
        }
        return (title, guidance, action)
    }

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
        var originNotice: IncidentNotice?
        var revealAttempt: UInt64 = 0

        if let fileURL {
            guidance = isOversized
                ? PreviewLimitNotice.revealGuidance
                : unconfirmed
                    ? "FluxMarkdown did not confirm opening this document in time. If the window does not appear, reveal the file in Finder to open it manually."
                    : "Could not open this document in FluxMarkdown. Reveal it in Finder to open it manually."
            recoveryTitle = PreviewLimitNotice.revealTitle
            let capturedToken = Self.documentToken(for: view)
            recovery = { [weak view] in
                guard let hostView = view,
                      let currentNotice = originNotice,
                      !currentNotice.dismissed,
                      currentNotice.superview === hostView,
                      Self.documentToken(for: hostView) == capturedToken else { return }
                revealAttempt &+= 1
                let capturedAttempt = revealAttempt
                let isCurrent: () -> Bool = { [weak view] in
                    guard let v = view, let n = originNotice, !n.dismissed, n.superview === v, revealAttempt == capturedAttempt else { return false }
                    return Self.documentToken(for: v) == capturedToken
                }
                let inspector = Self.revealInspectorForTesting ?? { DocumentFinderReveal.inspect($0) }
                let activate = Self.revealActivateViewerForTesting ?? { NSWorkspace.shared.activateFileViewerSelecting($0) }
                let openFolder = Self.revealOpenFolderForTesting ?? { NSWorkspace.shared.open($0) }
                let copyWriter = Self.revealCopyTextWriterForTesting ?? { SafePasteboard.write($0) }
                DocumentFinderReveal.revealAsync(fileURL, isCurrent: isCurrent, inspector: inspector, activateFileViewer: activate) { [weak view] outcome in
                    guard isCurrent(), let v = view, let activeNotice = originNotice else { return }
                    if outcome == .revealed {
                        activeNotice.removeFromSuperview()
                        return
                    }
                    guard let failure = DocumentFinderReveal.failurePresentation(
                        for: outcome,
                        originalURL: fileURL,
                        openFolder: openFolder,
                        onFolderOpenFailure: { [weak view] failedURL in
                            guard let v = view, Self.documentToken(for: v) == capturedToken else { return }
                            let inc = ErrorFeedback.capture(.link, reason: .resourceUnavailable, stage: "reveal-finder", useCachedPreferences: true)
                            Self.attachCopyLinkFailure(to: v, incident: inc, text: failedURL.path, guidance: DocumentFinderReveal.finderGuidanceKey, recoveryTitleKey: "Copy Document Path", failureMessageKey: "Could not copy the document path. Select it below to copy manually.", writer: copyWriter)
                        },
                        onCopyFailure: { [weak view] failedURL in
                            guard let v = view, Self.documentToken(for: v) == capturedToken else { return }
                            let inc = ErrorFeedback.capture(.copy, reason: .operationFailed, stage: "finder-copy-path", useCachedPreferences: true)
                            Self.attachCopyLinkFailure(to: v, incident: inc, text: failedURL.path, guidance: "Could not copy the document path. Select it below to copy manually.", recoveryTitleKey: "Copy Document Path", failureMessageKey: "Could not copy the document path. Select it below to copy manually.", revealSelectableImmediately: true, writer: copyWriter)
                        }
                    ) else { return }
                    let revealIncident = ErrorFeedback.capture(.fileRead, error: failure.error, reason: failure.reason, stage: "reveal-finder", useCachedPreferences: true)
                    let action: () -> Void
                    if failure.recoveryTitle == "Copy Document Path", let customWriter = Self.revealCopyTextWriterForTesting {
                        action = { [weak view] in
                            guard let v = view, Self.documentToken(for: v) == capturedToken else { return }
                            if !customWriter(fileURL.path) {
                                let inc = ErrorFeedback.capture(.copy, reason: .operationFailed, stage: "finder-copy-path", useCachedPreferences: true)
                                Self.attachCopyLinkFailure(
                                    to: v,
                                    incident: inc,
                                    text: fileURL.path,
                                    guidance: "Could not copy the document path. Select it below to copy manually.",
                                    recoveryTitleKey: "Copy Document Path",
                                    failureMessageKey: "Could not copy the document path. Select it below to copy manually.",
                                    revealSelectableImmediately: true,
                                    writer: customWriter
                                )
                            }
                        }
                    } else {
                        action = failure.recoveryAction
                    }
                    Self.attach(to: v, incident: revealIncident, guidance: failure.guidance, recoveryTitle: failure.recoveryTitle, recovery: action, dismissesOnRecovery: false, preserveOtherKinds: true)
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
            onDismiss: { revealAttempt &+= 1 },
            noticeGroupKey: "open-document"
        )
        originNotice = attached
        return attached
    }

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
            if guidance != failureMessageKey {
                let l = NSTextField(wrappingLabelWithString: ErrorFeedback.text(failureMessageKey))
                l.font = .systemFont(ofSize: 11)
                l.textColor = .secondaryLabelColor
                l.userInterfaceLayoutDirection = dir
                stack.addArrangedSubview(l)
                l.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                failureLabel = l
            }
            let field = NSTextField(wrappingLabelWithString: text)
            field.isSelectable = true
            field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            field.userInterfaceLayoutDirection = dir
            stack.addArrangedSubview(field)
            field.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            mountedNotice?.needsLayout = true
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
        if revealSelectableImmediately { revealSelectable() }
        notice.refreshAdditionalLocalization = {
            let dir: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
            failureLabel?.userInterfaceLayoutDirection = dir
            failureLabel?.stringValue = ErrorFeedback.text(failureMessageKey)
            selectableField?.userInterfaceLayoutDirection = dir
        }
        mount(notice, in: view, preserveOtherKinds: true)
    }
}
