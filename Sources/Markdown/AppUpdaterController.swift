import Cocoa
import Sparkle
import Combine

/// Uses Sparkle's normal UI except for actionable, app-localized error recovery.
final class UpdateErrorUserDriver: SPUStandardUserDriver {
    static let downloadURL = URL(string: "https://github.com/xykong/flux-markdown/releases/latest")!
    private let presentRecovery: (UpdateRecoveryPanel) -> NSApplication.ModalResponse
    private let presentAlert: (NSAlert) -> NSApplication.ModalResponse
    private let openURL: (URL) -> Bool
    private let reportIncident: (IncidentDraft) -> Void
    private let copyToPasteboard: (String) -> Bool
    private let targetVersionProvider: () -> String?

    init(hostBundle: Bundle = .main,
         presentRecovery: @escaping (UpdateRecoveryPanel) -> NSApplication.ModalResponse = { $0.runModal() },
         presentAlert: @escaping (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() },
         openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         reportIncident: @escaping (IncidentDraft) -> Void = { ErrorFeedback.report($0) },
         copyToPasteboard: @escaping (String) -> Bool = { SafePasteboard.write($0) },
         targetVersionProvider: @escaping () -> String? = { UpdateDelegate.shared.targetVersion }) {
        self.presentRecovery = presentRecovery
        self.presentAlert = presentAlert
        self.openURL = openURL
        self.reportIncident = reportIncident
        self.copyToPasteboard = copyToPasteboard
        self.targetVersionProvider = targetVersionProvider
        super.init(hostBundle: hostBundle, delegate: nil)
    }

    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        // Close Sparkle's checking/progress windows before presenting recovery.
        dismissUpdateInstallation()
        // R42 Host F-10: Capture update error diagnostics & panel direction from cached preferences
        // so a stalled home volume never freezes manual update recovery.
        let cachedLang = ErrorFeedback.preferenceProvider().cachedUILanguage
        let draft = IncidentDraft(ErrorFeedback.capture(.update, error: error, targetVersion: targetVersionProvider(), useCachedPreferences: true))
        let response = presentRecovery(UpdateRecoveryPanel(draft: draft, languagePreference: cachedLang))
        var shouldReportAfterAcknowledgement = (response == .alertSecondButtonReturn)
        let shouldPrepareMaterialsAfterAcknowledgement = (response == UpdateRecoveryPanel.materialsResponse)
        defer {
            acknowledgement()
            if shouldReportAfterAcknowledgement { reportIncident(draft) }
            if shouldPrepareMaterialsAfterAcknowledgement { ErrorFeedback.prepareMaterials(draft) }
        }
        if response == .alertFirstButtonReturn, !openURL(Self.downloadURL) {
            // Record the browser-launch failure step on the update incident so reporting from
            // the fallback dialog preserves both the original update error and the download-page failure (H5-30).
            if draft.incident.steps.count < 12 {
                draft.incident.steps.append(IncidentStep(kind: .browser, phase: .failed, date: Date()))
            }
            draft.incident.stage = "open-download-page"
            // Preserve the update incident context and offer contextual reporting right from
            // the manual-download browser failure dialog, while keeping Sparkle acknowledgement once.
            let fallback = NSAlert()
            fallback.messageText = NSLocalizedString("Could Not Open Download Page", comment: "Browser launch failure")
            fallback.informativeText = NSLocalizedString("Copy the download link and paste it into your browser to download the latest version.", comment: "Manual browser fallback")
            fallback.accessoryView = downloadAddress(for: draft)
            fallback.addButton(withTitle: NSLocalizedString("Copy Download Link", comment: "Copy official download address"))
            fallback.addButton(withTitle: NSLocalizedString("Close", comment: "Close recovery window"))
            fallback.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
            let fallbackResponse = presentAlert(fallback)
            if fallbackResponse == .alertFirstButtonReturn {
                if !copyToPasteboard(Self.downloadURL.absoluteString) {
                    if draft.incident.steps.count < 12 {
                        draft.incident.steps.append(IncidentStep(kind: .copy, phase: .failed, date: Date()))
                    }
                    draft.incident.stage = "copy-download-link"
                    // Clipboard write failed: present explicit failure guidance with selectable URL,
                    // a working bounded retry, Close, and Report.
                    let retryAlert = NSAlert()
                    retryAlert.messageText = NSLocalizedString("Could Not Open Download Page", comment: "Browser launch failure")
                    retryAlert.informativeText = ErrorFeedback.text("Could not copy the link. Select it below to copy manually.")
                    retryAlert.accessoryView = downloadAddress(for: draft)
                    retryAlert.addButton(withTitle: NSLocalizedString("Copy Download Link", comment: "Copy official download address"))
                    retryAlert.addButton(withTitle: NSLocalizedString("Close", comment: "Close recovery window"))
                    retryAlert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
                    let retryResponse = presentAlert(retryAlert)
                    if retryResponse == .alertFirstButtonReturn {
                        if !copyToPasteboard(Self.downloadURL.absoluteString) {
                            if draft.incident.steps.count < 12 {
                                draft.incident.steps.append(IncidentStep(kind: .copy, phase: .failed, date: Date()))
                            }
                            // Keep selectable download URL visible with explicit feedback on second clipboard rejection.
                            let finalAlert = NSAlert()
                            finalAlert.messageText = NSLocalizedString("Could Not Open Download Page", comment: "Browser launch failure")
                            finalAlert.informativeText = ErrorFeedback.text("Could not copy the link. Select it below to copy manually.")
                            finalAlert.accessoryView = downloadAddress(for: draft)
                            finalAlert.addButton(withTitle: NSLocalizedString("Close", comment: "Close recovery window"))
                            finalAlert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
                            if presentAlert(finalAlert) == .alertSecondButtonReturn {
                                shouldReportAfterAcknowledgement = true
                            }
                        }
                    } else if retryResponse == .alertThirdButtonReturn {
                        shouldReportAfterAcknowledgement = true
                    }
                }
            } else if fallbackResponse == .alertThirdButtonReturn {
                shouldReportAfterAcknowledgement = true
            }
        }
    }

    private func downloadAddress(for draft: IncidentDraft) -> NSView {
        IncidentFeedbackControls.makeFallbackAccessory(
            address: Self.downloadURL.absoluteString,
            draft: draft
        )
    }
}

/// Native update recovery UI. The direct report and optional details share the frozen draft.
final class UpdateRecoveryPanel: NSObject {
    private final class FlippedDetailsContainerView: NSView {
        override var isFlipped: Bool { true }
    }

    static let materialsResponse = NSApplication.ModalResponse(rawValue: 1003)
    let heading = NSTextField(labelWithString: ErrorFeedback.text("Update could not be completed"))
    let guidance = NSTextField(wrappingLabelWithString: ErrorFeedback.text(FailureKind.update.guidance))
    let disclosure = NSButton()
    let details = NSStackView()
    private let detailsScrollView = NSScrollView()
    private let detailsDocumentView = FlippedDetailsContainerView()
    private var detailsScrollHeightConstraint: NSLayoutConstraint?
    private let footerNote = NSTextField(wrappingLabelWithString: ErrorFeedback.text(
        "Feedback opens GitHub with this error and optional diagnostics. You review it before posting."
    ))
    private(set) var actionButtons: [NSButton] = []
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 232),
                                styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    private let content = NSStackView()
    private var width: CGFloat = 520
    private var headerWidthConstraint: NSLayoutConstraint?
    private var guidanceWidthConstraint: NSLayoutConstraint?
    private var instructionsWidthConstraint: NSLayoutConstraint?
    private var detailsScrollWidthConstraint: NSLayoutConstraint?
    private var detailsContentWidthConstraint: NSLayoutConstraint?
    private var footerWidthConstraint: NSLayoutConstraint?
    private var lineWidthConstraint: NSLayoutConstraint?
    private var actionsWidthConstraint: NSLayoutConstraint?
    /// Test-accessible draft reference and non-modal response hook so tests can drive the real
    /// embedded controls without launching modal UI (H17-39).
    let draftForTesting: IncidentDraft
    var onFinishForTesting: ((NSApplication.ModalResponse) -> Void)?
    /// Optional test override supplying compact visible screen bounds for H22-63 clamping verification.
    var visibleScreenFrameProviderForTesting: (() -> CGRect?)?
    var panelFrameForTesting: CGRect { panel.frame }
    var contentLayoutDirectionForTesting: NSUserInterfaceLayoutDirection {
        panel.contentView?.userInterfaceLayoutDirection ?? .leftToRight
    }
    var detailsScrollViewForTesting: NSScrollView { detailsScrollView }

    private static func applyLayoutDirection(_ direction: NSUserInterfaceLayoutDirection, to root: NSView) {
        root.userInterfaceLayoutDirection = direction
        for sub in root.subviews {
            applyLayoutDirection(direction, to: sub)
        }
    }

    private let activeDirection: NSUserInterfaceLayoutDirection
    private(set) var disclosureSymbolNameForTesting: String = ""

    init(
        draft: IncidentDraft,
        languagePreference: String = ErrorFeedback.preferenceProvider().cachedUILanguage,
        visibleScreenFrameProvider: (() -> CGRect?)? = nil
    ) {
        self.draftForTesting = draft
        self.visibleScreenFrameProviderForTesting = visibleScreenFrameProvider
        self.activeDirection = InterfaceLayoutDirection.appKit(for: languagePreference)
        super.init()
        panel.title = heading.stringValue
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = .windowBackgroundColor
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.animationBehavior = .alertPanel

        let icon = NSImageView(image: NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 32, weight: .medium)
        icon.contentTintColor = .controlAccentColor
        icon.setAccessibilityElement(false)
        icon.widthAnchor.constraint(equalToConstant: 40).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 40).isActive = true
        heading.font = .systemFont(ofSize: 20, weight: .semibold)
        guidance.font = .systemFont(ofSize: 13)
        guidance.textColor = .secondaryLabelColor
        let message = vertical([heading, guidance], spacing: 5)
        let header = NSStackView(views: [icon, message])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 13

        let close = ErrorActionButton(title: ErrorFeedback.text("Close")) { [weak self] in
            self?.finish(.alertThirdButtonReturn)
        }
        close.keyEquivalent = "\u{1b}"
        let report = ErrorActionButton(title: ErrorFeedback.text("Report This Problem")) { [weak self] in
            self?.finish(.alertSecondButtonReturn)
        }
        report.setAccessibilityHelp(ErrorFeedback.alertDisclosure(includeDiagnostics: draft.includeDiagnostics))
        let download = ErrorActionButton(title: ErrorFeedback.text("Download Latest Version")) { [weak self] in
            self?.finish(.alertFirstButtonReturn)
        }
        download.keyEquivalent = "\r"
        download.bezelColor = .controlAccentColor
        panel.defaultButtonCell = download.cell as? NSButtonCell
        actionButtons = [close, report, download]
        let preferredWidth = max(520, actionButtons.reduce(82) { $0 + $1.fittingSize.width })
        let initialVisible = visibleScreenFrameProvider?() ?? panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        if let initialVisible {
            let maxAllowedWidth = max(320, initialVisible.width - 24)
            width = min(preferredWidth, maxAllowedWidth)
        } else {
            width = preferredWidth
        }
        let spacer = NSView()
        let actions = NSStackView(views: [close, spacer, report, download])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8
        actions.setHuggingPriority(.defaultLow, for: .horizontal)

        disclosure.title = ErrorFeedback.text("Installation and Feedback Options")
        disclosure.target = self
        disclosure.action = #selector(toggleDetails)
        disclosure.setButtonType(.pushOnPushOff)
        disclosure.isBordered = false
        disclosure.imagePosition = .imageLeading
        disclosure.imageHugsTitle = true
        updateDisclosureIcon()

        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 9
        let how = NSTextField(labelWithString: ErrorFeedback.text("How to Install…"))
        how.font = .systemFont(ofSize: 13, weight: .semibold)
        let instructions = NSTextField(wrappingLabelWithString: ErrorFeedback.text(
            "Download and open FluxMarkdown.dmg, quit FluxMarkdown, then drag the app into Applications and choose Replace."
        ))
        instructions.font = .systemFont(ofSize: 12)
        instructions.textColor = .secondaryLabelColor
        details.addArrangedSubview(how)
        details.addArrangedSubview(instructions)
        details.setCustomSpacing(14, after: instructions)
        details.addArrangedSubview(IncidentFeedbackControls(
            draft: draft,
            prepareMaterials: { [weak self] in
                self?.finish(Self.materialsResponse)
            },
            onIncludeDiagnosticsChanged: { [weak report] included in
                report?.setAccessibilityHelp(ErrorFeedback.alertDisclosure(includeDiagnostics: included))
            }
        ))

        // Wrap expandable details in a bounded NSScrollView so expanding on compact displays
        // keeps primary actions, reporting, and Escape strictly inside the visible frame (H22-63).
        detailsScrollView.drawsBackground = false
        detailsScrollView.borderType = .noBorder
        detailsScrollView.hasVerticalScroller = true
        detailsScrollView.hasHorizontalScroller = false
        detailsScrollView.autohidesScrollers = true
        detailsScrollView.translatesAutoresizingMaskIntoConstraints = false
        detailsDocumentView.translatesAutoresizingMaskIntoConstraints = false
        details.translatesAutoresizingMaskIntoConstraints = false
        detailsDocumentView.addSubview(details)
        detailsScrollView.documentView = detailsDocumentView
        detailsScrollView.isHidden = true
        details.isHidden = true

        footerNote.font = .systemFont(ofSize: 11)
        footerNote.textColor = .secondaryLabelColor
        let line = NSBox()
        line.boxType = .separator

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.detachesHiddenViews = true
        [header, disclosure, detailsScrollView, line, footerNote, actions].forEach(content.addArrangedSubview)
        content.setCustomSpacing(18, after: header)
        content.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 19, right: 24)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 232))
        panel.contentView = container
        container.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        let innerWidth = max(272, width - 48)
        let hW = header.widthAnchor.constraint(equalToConstant: innerWidth)
        let gW = guidance.widthAnchor.constraint(equalToConstant: max(180, innerWidth - 53))
        let iW = instructions.widthAnchor.constraint(equalToConstant: max(220, innerWidth - 12))
        let sW = detailsScrollView.widthAnchor.constraint(equalToConstant: innerWidth)
        let dW = details.widthAnchor.constraint(equalToConstant: max(220, innerWidth - 12))
        let sH = detailsScrollView.heightAnchor.constraint(equalToConstant: 0)
        let fW = footerNote.widthAnchor.constraint(equalToConstant: innerWidth)
        let lW = line.widthAnchor.constraint(equalToConstant: innerWidth)
        let aW = actions.widthAnchor.constraint(equalToConstant: innerWidth)
        headerWidthConstraint = hW
        guidanceWidthConstraint = gW
        instructionsWidthConstraint = iW
        detailsScrollWidthConstraint = sW
        detailsContentWidthConstraint = dW
        detailsScrollHeightConstraint = sH
        footerWidthConstraint = fW
        lineWidthConstraint = lW
        actionsWidthConstraint = aW
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
            details.leadingAnchor.constraint(equalTo: detailsDocumentView.leadingAnchor),
            details.trailingAnchor.constraint(equalTo: detailsDocumentView.trailingAnchor),
            details.topAnchor.constraint(equalTo: detailsDocumentView.topAnchor),
            details.bottomAnchor.constraint(equalTo: detailsDocumentView.bottomAnchor),
            hW, gW, iW, sW, dW, sH, fW, lW, aW
        ])
        Self.applyLayoutDirection(activeDirection, to: container)
        updateDisclosureIcon()
        panel.initialFirstResponder = download
        resize(animated: false)
    }

    private func vertical(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    private func updateDisclosureIcon() {
        let effectiveDirection = panel.contentView?.userInterfaceLayoutDirection ?? activeDirection
        let isRTL = (effectiveDirection == .rightToLeft)
        let collapsed = isRTL ? "chevron.backward" : "chevron.forward"
        let name = disclosure.state == .on ? "chevron.down" : collapsed
        disclosureSymbolNameForTesting = name
        disclosure.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    func toggleDetailsForTesting() {
        disclosure.state = (disclosure.state == .on) ? .off : .on
        toggleDetails()
    }

    @objc private func toggleDetails() {
        let expanded = disclosure.state == .on
        details.isHidden = !expanded
        detailsScrollView.isHidden = !expanded
        footerNote.isHidden = expanded
        updateDisclosureIcon()
        resize(animated: panel.isVisible)
    }

    private func resize(animated: Bool) {
        let visible = visibleScreenFrameProviderForTesting?() ?? panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let targetWidth: CGFloat
        if let visible {
            targetWidth = min(width, max(320, visible.width - 24))
        } else {
            targetWidth = width
        }
        let innerWidth = max(272, targetWidth - 48)
        headerWidthConstraint?.constant = innerWidth
        guidanceWidthConstraint?.constant = max(180, innerWidth - 53)
        instructionsWidthConstraint?.constant = max(220, innerWidth - 12)
        detailsScrollWidthConstraint?.constant = innerWidth
        detailsContentWidthConstraint?.constant = max(220, innerWidth - 12)
        footerWidthConstraint?.constant = innerWidth
        lineWidthConstraint?.constant = innerWidth
        actionsWidthConstraint?.constant = innerWidth

        if !detailsScrollView.isHidden {
            details.layoutSubtreeIfNeeded()
            let naturalDetailsHeight = ceil(details.fittingSize.height)
            detailsDocumentView.frame = NSRect(x: 0, y: 0, width: innerWidth, height: naturalDetailsHeight)
            detailsScrollHeightConstraint?.constant = 0
            content.layoutSubtreeIfNeeded()
            let chromeHeight = ceil(content.fittingSize.height)
            let maxContentHeight: CGFloat
            if let visible {
                let frameOverhead = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: targetWidth, height: 200)).height - 200
                maxContentHeight = max(180, visible.height - 24 - max(0, frameOverhead))
            } else {
                maxContentHeight = chromeHeight + naturalDetailsHeight
            }
            let availableForDetails = max(80, maxContentHeight - chromeHeight)
            detailsScrollHeightConstraint?.constant = min(naturalDetailsHeight, availableForDetails)
        } else {
            detailsScrollHeightConstraint?.constant = 0
        }

        content.layoutSubtreeIfNeeded()
        var height = ceil(content.fittingSize.height)
        if let visible {
            let frameOverhead = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: targetWidth, height: 200)).height - 200
            let maxContentHeight = max(160, visible.height - 24 - max(0, frameOverhead))
            height = min(height, maxContentHeight)
        }
        var frame = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: targetWidth, height: height))
        frame.origin = NSPoint(x: panel.frame.minX, y: panel.frame.maxY - frame.height)
        if let visible {
            if frame.width > visible.width { frame.size.width = visible.width }
            if frame.height > visible.height { frame.size.height = visible.height }
            if frame.minY < visible.minY { frame.origin.y = visible.minY }
            if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
            if frame.minX < visible.minX { frame.origin.x = visible.minX }
            if frame.maxX > visible.maxX { frame.origin.x = visible.maxX - frame.width }
        }
        panel.setFrame(frame, display: panel.isVisible, animate: animated)
        panel.recalculateKeyViewLoop()
    }

    func runModal() -> NSApplication.ModalResponse {
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        let response = NSApp.runModal(for: panel)
        panel.orderOut(nil)
        return response
    }

    private func finish(_ response: NSApplication.ModalResponse) {
        if let onFinishForTesting {
            onFinishForTesting(response)
            return
        }
        NSApp.stopModal(withCode: response)
    }
}

final class AppUpdaterController: ObservableObject {
    let updater: SPUUpdater
    @Published private(set) var canCheckForUpdates = false
    private var checkObservation: NSKeyValueObservation?

    init() {
        let driver = UpdateErrorUserDriver()
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main,
                             userDriver: driver, delegate: UpdateDelegate.shared)
        checkObservation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let canCheck = updater.canCheckForUpdates
            if Thread.isMainThread {
                self?.canCheckForUpdates = canCheck
            } else {
                DispatchQueue.main.async {
                    self?.canCheckForUpdates = canCheck
                }
            }
        }
        do {
            try updater.start()
        } catch {
            // Let application startup finish before showing a configuration failure.
            DispatchQueue.main.async { driver.showUpdaterError(error, acknowledgement: {}) }
        }
    }

    func checkForUpdates() { updater.checkForUpdates() }
}
