import AppKit
import UniformTypeIdentifiers

final class IncidentReportWindow: NSWindowController, NSWindowDelegate {
    let draft: IncidentDraft
    var attachmentClient: () -> FeedbackAttachmentClient = { FeedbackAttachmentClient() }
    var openFeedback: (IncidentDraft) -> Void = { ErrorFeedback.report($0) }
    var copyToPasteboard: (String) -> Bool = { SafePasteboard.write($0) }
    var onClose: (() -> Void)?

    private let notes = NSTextView()
    private let details = NSTextView()
    private let technical = NSStackView()
    private let failureActions = NSStackView()
    private let attachmentInfo = NSTextField(wrappingLabelWithString: "")
    private let includeFile = NSButton(checkboxWithTitle: ErrorFeedback.text("Include current document"), target: nil, action: nil)
    private let revealFile = NSButton(title: ErrorFeedback.text("Review Attachment…"), target: nil, action: nil)
    private let shareFile = NSButton(checkboxWithTitle: ErrorFeedback.text("Share attachment download link publicly"), target: nil, action: nil)
    private var preparingAttachment = false
    private var uploadTask: Task<Void, Never>?
    private let submit = NSButton()
    private let deleteAttachment = NSButton()
    private var continueWhenReady = false
    private var isClosed = false
    private let status = NSTextField(wrappingLabelWithString: "")

    internal var isSubmitEnabledForTesting: Bool { submit.isEnabled }
    internal var statusTextForTesting: String { status.stringValue }

    init(draft: IncidentDraft) {
        self.draft = draft
        draft.prepareDefaultContent()
        if draft.materialContext?.document == nil {
            draft.includeDocument = false
        }
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.isFloatingPanel = false
        window.title = ErrorFeedback.text("Report This Problem")
        window.minSize = NSSize(width: 540, height: 700)

        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(wrappingLabelWithString: ErrorFeedback.text(draft.incident.displayTitle))
        heading.font = .boldSystemFont(ofSize: 16)
        content.addArrangedSubview(heading)

        let guidance = NSTextField(wrappingLabelWithString: ErrorFeedback.text(draft.incident.guidance))
        guidance.textColor = .secondaryLabelColor
        content.addArrangedSubview(guidance)
        content.addArrangedSubview(NSTextField(labelWithString: ErrorFeedback.text("Feedback description")))

        var scrollViews: [NSScrollView] = []
        func scroll(_ view: NSTextView, height: CGFloat) -> NSScrollView {
            let s = NSScrollView()
            s.documentView = view
            s.hasVerticalScroller = true
            s.borderType = .bezelBorder
            view.isRichText = false
            view.isVerticallyResizable = true
            view.autoresizingMask = [.width]
            view.textContainer?.widthTracksTextView = true
            s.heightAnchor.constraint(greaterThanOrEqualToConstant: height).isActive = true
            scrollViews.append(s)
            return s
        }

        notes.string = draft.notes
        notes.setAccessibilityLabel(ErrorFeedback.text("Feedback description"))
        content.addArrangedSubview(scroll(notes, height: 100))

        includeFile.target = self
        includeFile.action = #selector(toggleDocument(_:))
        includeFile.state = draft.includeDocument ? .on : .off
        content.addArrangedSubview(includeFile)

        shareFile.target = self
        shareFile.action = #selector(toggleSharing(_:))
        shareFile.state = draft.shareAttachment ? .on : .off
        shareFile.isEnabled = draft.includeDocument
        content.addArrangedSubview(shareFile)

        attachmentInfo.font = .systemFont(ofSize: 11)
        attachmentInfo.textColor = .secondaryLabelColor
        attachmentInfo.isSelectable = true
        content.addArrangedSubview(attachmentInfo)

        let attachmentActions = NSStackView()
        revealFile.target = self
        revealFile.action = #selector(reviewAttachment)
        revealFile.isEnabled = false
        attachmentActions.addArrangedSubview(revealFile)
        attachmentActions.addArrangedSubview(NSButton(
            title: ErrorFeedback.text("Choose Another Document…"),
            target: self,
            action: #selector(chooseDocument)
        ))
        deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment")
        deleteAttachment.target = self
        deleteAttachment.action = #selector(revokeAttachment)
        deleteAttachment.isHidden = ((try? FeedbackAttachmentJob.loadIfPresent(draft.incident.id)) ?? nil) == nil
        content.addArrangedSubview(attachmentActions)
        content.addArrangedSubview(deleteAttachment)

        let sharing = NSTextField(wrappingLabelWithString: ErrorFeedback.text(
            "Attachments go to FluxMarkdown (t.xykong.cc), privately by default. Maintainers retrieve private files through audited access, and host administrators have storage access; GitHub shows a reference only. Enable public sharing to publish a download link. Unlinked files expire in 7 days; private files within 30 days. You can delete uploaded files here."
        ))
        sharing.font = .systemFont(ofSize: 11)
        sharing.textColor = .secondaryLabelColor
        content.addArrangedSubview(sharing)
        sharing.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true

        let disclosure = NSButton(title: "▸ " + ErrorFeedback.text("Diagnostic report"), target: self, action: #selector(toggleTechnical(_:)))
        disclosure.setButtonType(.pushOnPushOff)
        disclosure.bezelStyle = .inline
        disclosure.setAccessibilityValue("collapsed")
        content.addArrangedSubview(disclosure)

        technical.orientation = .vertical
        technical.alignment = .leading
        technical.spacing = 8
        let include = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: self, action: #selector(toggle(_:)))
        include.state = draft.includeDiagnostics ? .on : .off
        technical.addArrangedSubview(include)
        details.string = draft.incident.report
        details.isEditable = false
        details.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        technical.addArrangedSubview(scroll(details, height: 160))
        technical.isHidden = true
        content.addArrangedSubview(technical)

        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        status.isSelectable = true
        content.addArrangedSubview(status)

        for (title, action) in [("Copy Report", #selector(copyReport)), ("Save Report…", #selector(saveReport))] {
            failureActions.addArrangedSubview(NSButton(title: ErrorFeedback.text(title), target: self, action: action))
        }
        failureActions.isHidden = true
        content.addArrangedSubview(failureActions)

        let actions = NSStackView()
        actions.spacing = 10
        let cancel = NSButton(title: ErrorFeedback.text("Cancel"), target: self, action: #selector(dismiss))
        cancel.keyEquivalent = "\u{1b}"
        submit.title = ErrorFeedback.text(draft.includeDocument ? "Upload Attachment and Continue…" : "Continue Without Attachment…")
        submit.target = self
        submit.action = #selector(openPage)
        submit.keyEquivalent = "\r"
        actions.addArrangedSubview(cancel)
        actions.addArrangedSubview(submit)
        content.addArrangedSubview(actions)

        for text in [heading, guidance, status, attachmentInfo] {
            text.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        if let rootView = window.contentView {
            rootView.addSubview(content)
            for s in scrollViews { s.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 24),
                content.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -24),
                content.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 20),
                content.bottomAnchor.constraint(lessThanOrEqualTo: rootView.bottomAnchor, constant: -20)
            ])
        }
        window.initialFirstResponder = notes
        window.center()
        prepareAttachment()
    }

    required init?(coder: NSCoder) { nil }

    func updateStatus(failed: Bool, unconfirmed: Bool = false) {
        failureActions.isHidden = !failed
        if failed {
            status.stringValue = ErrorFeedback.text(
                unconfirmed
                    ? "The feedback page launch could not be confirmed. Check your browser, or copy or save this report."
                    : "The feedback page could not be opened. Copy or save this report and try again later."
            )
        } else {
            status.stringValue = ErrorFeedback.text("Opens GitHub with this error and system information. You confirm publication there.")
        }
    }

    @objc private func toggleTechnical(_ sender: NSButton) {
        technical.isHidden = sender.state != .on
        sender.title = (technical.isHidden ? "▸ " : "▾ ") + ErrorFeedback.text("Diagnostic report")
        sender.setAccessibilityValue(technical.isHidden ? "collapsed" : "expanded")
        if !technical.isHidden, let window {
            var frame = window.frame
            frame.size.height = max(frame.height, 860)
            window.setFrame(frame, display: true)
        }
    }

    @objc private func toggle(_ sender: NSButton) {
        draft.includeDiagnostics = sender.state == .on
        prepareAttachment()
    }

    @objc private func dismiss() {
        if draft.restoredUpload, uploadTask == nil,
           var job = (try? FeedbackAttachmentJob.loadIfPresent(draft.incident.id)) ?? nil,
           !job.opened {
            if job.receipt == nil && job.uploadState == .staged {
                try? FileManager.default.removeItem(at: job.folder)
            } else {
                job.opened = true
                try? job.save(writeDocument: false)
            }
        }
        window?.close()
    }

    private func prepareAttachment(continueToGitHub: Bool = false) {
        guard uploadTask == nil else { return }
        submit.title = ErrorFeedback.text(draft.includeDocument ? "Upload Attachment and Continue…" : "Continue Without Attachment…")
        shareFile.isEnabled = draft.includeDocument
        guard draft.includeDocument else {
            draft.uploadedAttachment = nil
            draft.uploadedAttachmentReference = nil
            attachmentInfo.stringValue = ErrorFeedback.text("Document excluded.")
            revealFile.isEnabled = false
            if continueToGitHub { openFeedback(draft) }
            return
        }
        if draft.restoredUpload,
           let job = (try? FeedbackAttachmentJob.loadIfPresent(draft.incident.id)) ?? nil,
           job.document == draft.materialContext?.document,
           job.notes == notes.string,
           job.includeDiagnostics == draft.includeDiagnostics,
           (job.sharePublic ?? false) == draft.shareAttachment,
           FileManager.default.fileExists(atPath: job.zip.path) {
            draft.attachmentURL = job.zip
            draft.attachmentFingerprint = job.fingerprint
            attachmentInfo.stringValue = draft.documentName + " · " + ErrorFeedback.text(
                job.receipt == nil ? "ZIP ready locally; not uploaded." : "A previous upload is saved. Continue to verify its receipt."
            )
            revealFile.isEnabled = true
            if continueToGitHub { uploadAttachment(job.zip) }
            return
        }
        if preparingAttachment {
            continueWhenReady = continueWhenReady || continueToGitHub
            return
        }
        preparingAttachment = true
        continueWhenReady = continueToGitHub
        revealFile.isEnabled = false
        attachmentInfo.stringValue = ErrorFeedback.text("Preparing current document…")
        draft.notes = notes.string
        let snapshot = IncidentDraft(draft.incident)
        snapshot.notes = draft.notes
        snapshot.includeDiagnostics = draft.includeDiagnostics
        snapshot.materialContext = draft.materialContext
        snapshot.attachmentResources = draft.attachmentResources

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try snapshot.prepareDocumentAttachment() }
            DispatchQueue.main.async {
                guard let self, !self.isClosed else { return }
                self.preparingAttachment = false
                let shouldContinue = self.continueWhenReady
                self.continueWhenReady = false
                guard self.draft.includeDocument else {
                    self.attachmentInfo.stringValue = ErrorFeedback.text("Document excluded.")
                    self.revealFile.isEnabled = false
                    if shouldContinue { self.openFeedback(self.draft) }
                    return
                }
                if self.draft.materialContext?.document != snapshot.materialContext?.document
                    || self.draft.attachmentResources != snapshot.attachmentResources
                    || self.draft.includeDiagnostics != snapshot.includeDiagnostics
                    || (shouldContinue && self.notes.string != snapshot.notes) {
                    self.prepareAttachment(continueToGitHub: shouldContinue)
                    return
                }
                switch result {
                case .success(let url):
                    self.draft.attachmentURL = url
                    self.draft.attachmentFingerprint = snapshot.attachmentFingerprint
                    self.attachmentInfo.stringValue = self.draft.documentName + " · " + ErrorFeedback.text("ZIP ready locally; not uploaded.")
                    self.revealFile.isEnabled = true
                    if shouldContinue { self.uploadAttachment(url) }
                case .failure:
                    self.attachmentInfo.stringValue = ErrorFeedback.text("Current document unavailable. Choose a document or uncheck its attachment to continue.")
                    self.revealFile.isEnabled = false
                }
            }
        }
    }

    private func uploadAttachment(_ url: URL) {
        guard uploadTask == nil else { return }
        draft.notes = notes.string
        let job: FeedbackAttachmentJob
        do {
            job = try FeedbackAttachmentJob.prepare(draft, zip: url)
        } catch {
            status.stringValue = ErrorFeedback.text("Could not prepare upload. Delete the previous uploaded attachment before changing it, or exclude the file to continue.")
            return
        }
        guard let expectedSHA = job.zipSHA256 else {
            status.stringValue = ErrorFeedback.text("Could not prepare upload. Delete the previous uploaded attachment before changing it, or exclude the file to continue.")
            return
        }
        submit.isEnabled = false
        includeFile.isEnabled = false
        shareFile.isEnabled = false
        deleteAttachment.isHidden = false
        attachmentInfo.stringValue = ErrorFeedback.text("Uploading and verifying attachment…")
        uploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.uploadTask = nil
                self.submit.isEnabled = true
                self.includeFile.isEnabled = true
                self.shareFile.isEnabled = self.draft.includeDocument
            }
            do {
                let receipt = try await FeedbackAttachmentCoordinator.shared.upload(
                    incident: job.incident.id,
                    expectedKey: job.key,
                    expectedSHA256: expectedSHA,
                    sharePublic: job.sharePublic ?? false,
                    client: self.attachmentClient()
                )
                self.deleteAttachment.isHidden = false
                guard !self.isClosed, !Task.isCancelled else { return }
                guard self.draft.includeDocument,
                      self.draft.materialContext?.document == job.document,
                      self.notes.string == job.notes,
                      self.draft.includeDiagnostics == job.includeDiagnostics,
                      self.draft.shareAttachment == (job.sharePublic ?? false) else {
                    self.status.stringValue = ErrorFeedback.text("Attachment uploaded. Your edits changed; delete the uploaded attachment before replacing it, or continue without a file.")
                    return
                }
                self.draft.uploadedAttachment = receipt.url
                self.draft.uploadedAttachmentReference = receipt.visibility == "private" ? receipt.reference : nil
                self.attachmentInfo.stringValue = ErrorFeedback.text(
                    receipt.visibility == "private"
                        ? "Attachment submitted privately; only maintainers can retrieve it."
                        : "Attachment uploaded and download verified."
                )
                self.openFeedback(self.draft)
            } catch {
                guard !self.isClosed else { return }
                self.status.stringValue = ErrorFeedback.text("Attachment upload or verification failed. Your draft is saved. Retry, or uncheck the attachment to continue.")
            }
        }
    }

    @objc private func revokeAttachment() {
        guard uploadTask == nil else { return }
        submit.isEnabled = false
        uploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.uploadTask = nil
                self.submit.isEnabled = true
            }
            do {
                let outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
                    incident: self.draft.incident.id,
                    client: self.attachmentClient()
                )
                if outcome != .nothingToRevoke {
                    self.draft.uploadedAttachment = nil
                    self.draft.uploadedAttachmentReference = nil
                    self.deleteAttachment.isHidden = true
                    self.attachmentInfo.stringValue = ErrorFeedback.text("Uploaded attachment deleted.")
                }
            } catch {
                self.status.stringValue = ErrorFeedback.text("Could not delete attachment. Keep this window and retry.")
            }
        }
    }

    @objc private func toggleSharing(_ sender: NSButton) {
        guard uploadTask == nil else {
            sender.state = draft.shareAttachment ? .on : .off
            return
        }
        draft.shareAttachment = sender.state == .on
        draft.uploadedAttachment = nil
        draft.uploadedAttachmentReference = nil
        prepareAttachment()
    }

    @objc private func toggleDocument(_ sender: NSButton) {
        draft.includeDocument = sender.state == .on
        prepareAttachment()
    }

    @objc private func reviewAttachment() {
        if let url = draft.attachmentURL {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func applyChosenDocument(_ url: URL) {
        do {
            let snapshot = try FeedbackReproduction.document(url)
            draft.materialContext = .captured(document: snapshot.source, url: url, first: nil, last: nil)
            draft.includeDocument = true
            draft.restoredUpload = false
            draft.attachmentResources = []
            includeFile.state = .on
            prepareAttachment()
        } catch {
            // Preserve previously captured content while clearing any stale prepared ZIP.
            draft.attachmentURL = nil
            revealFile.isEnabled = false
            let msg = ErrorFeedback.text("Could not read the selected document. Your previous captured content was kept; choose another file or uncheck the attachment to continue.")
            status.stringValue = msg
            attachmentInfo.stringValue = msg
        }
    }

    @objc private func chooseDocument() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let extensions = ["md", "markdown", "mdown", "mdx", "rmd", "qmd", "mdoc", "mdc", "mmd", "livemd", "mkd", "mkdn", "mkdown", "mdwn", "txt", "tsv"]
        var types = extensions.compactMap { UTType(filenameExtension: $0) }
        types.append(.plainText)
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url else { return }
        applyChosenDocument(url)
    }

    @objc private func openPage() {
        draft.notes = notes.string
        prepareAttachment(continueToGitHub: true)
    }

    @objc private func copyReport() {
        draft.notes = notes.string
        if copyToPasteboard(draft.report) {
            status.stringValue = ErrorFeedback.text("Report copied.")
        } else {
            status.stringValue = ErrorFeedback.text("Could not copy the report. Select the text or save it instead.")
        }
    }

    @objc private func saveReport() {
        draft.notes = notes.string
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "FluxMarkdown-report.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try draft.report.write(to: url, atomically: true, encoding: .utf8)
            status.stringValue = ErrorFeedback.text("Report saved.")
        } catch {
            status.stringValue = ErrorFeedback.text("Could not save the report. You can copy it instead.")
        }
    }

    func windowWillClose(_ notification: Notification) {
        isClosed = true
        uploadTask?.cancel()
        draft.notes = notes.string
        onClose?()
    }
}
