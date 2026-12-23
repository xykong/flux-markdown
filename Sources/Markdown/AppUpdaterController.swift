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
        let draft = IncidentDraft(ErrorFeedback.capture(.update, error: error, targetVersion: targetVersionProvider()))
        let response = presentRecovery(UpdateRecoveryPanel(draft: draft))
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
    static let materialsResponse = NSApplication.ModalResponse(rawValue: 1003)
    let heading = NSTextField(labelWithString: ErrorFeedback.text("Update could not be completed"))
    let guidance = NSTextField(wrappingLabelWithString: ErrorFeedback.text(FailureKind.update.guidance))
    let disclosure = NSButton()
    let details = NSStackView()
    private let footerNote = NSTextField(wrappingLabelWithString: ErrorFeedback.text(
        "Feedback opens GitHub with this error and optional diagnostics. You review it before posting."
    ))
    private(set) var actionButtons: [NSButton] = []
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 232),
                                styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    private let content = NSStackView()
    private var width: CGFloat = 520
    /// Test-accessible draft reference and non-modal response hook so tests can drive the real
    /// embedded controls without launching modal UI (H17-39).
    let draftForTesting: IncidentDraft
    var onFinishForTesting: ((NSApplication.ModalResponse) -> Void)?

    init(draft: IncidentDraft) {
        self.draftForTesting = draft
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
        report.setAccessibilityHelp(ErrorFeedback.disclosure)
        let download = ErrorActionButton(title: ErrorFeedback.text("Download Latest Version")) { [weak self] in
            self?.finish(.alertFirstButtonReturn)
        }
        download.keyEquivalent = "\r"
        download.bezelColor = .controlAccentColor
        panel.defaultButtonCell = download.cell as? NSButtonCell
        actionButtons = [close, report, download]
        width = max(520, actionButtons.reduce(82) { $0 + $1.fittingSize.width })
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
        details.addArrangedSubview(IncidentFeedbackControls(draft: draft, prepareMaterials: { [weak self] in
            self?.finish(Self.materialsResponse)
        }))
        details.isHidden = true

        footerNote.font = .systemFont(ofSize: 11)
        footerNote.textColor = .secondaryLabelColor
        let line = NSBox()
        line.boxType = .separator

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.detachesHiddenViews = true
        [header, disclosure, details, line, footerNote, actions].forEach(content.addArrangedSubview)
        content.setCustomSpacing(18, after: header)
        content.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 19, right: 24)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 232))
        panel.contentView = container
        container.addSubview(content)
        content.translatesAutoresizingMaskIntoConstraints = false
        let innerWidth = width - 48
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
            header.widthAnchor.constraint(equalToConstant: innerWidth),
            guidance.widthAnchor.constraint(equalToConstant: innerWidth - 53),
            instructions.widthAnchor.constraint(equalToConstant: innerWidth),
            footerNote.widthAnchor.constraint(equalToConstant: innerWidth),
            line.widthAnchor.constraint(equalToConstant: innerWidth),
            actions.widthAnchor.constraint(equalToConstant: innerWidth)
        ])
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
        let name = disclosure.state == .on ? "chevron.down" : "chevron.forward"
        disclosure.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    @objc private func toggleDetails() {
        details.isHidden = disclosure.state != .on
        footerNote.isHidden = !details.isHidden
        updateDisclosureIcon()
        resize(animated: panel.isVisible)
    }

    private func resize(animated: Bool) {
        content.layoutSubtreeIfNeeded()
        let height = ceil(content.fittingSize.height)
        var frame = panel.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: height))
        frame.origin = NSPoint(x: panel.frame.minX, y: panel.frame.maxY - frame.height)
        if let visible = panel.screen?.visibleFrame, frame.minY < visible.minY {
            frame.origin.y = visible.minY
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
