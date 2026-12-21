import AppKit
import UniformTypeIdentifiers

final class IncidentReportWindow: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    private struct ConsentSnapshot: Equatable {
        let includeDocument: Bool
        let shareAttachment: Bool
        let includeDiagnostics: Bool
        let document: String?
        let mode: String
        let resources: [URL]
        let notes: String
        let fingerprint: String?
        let zipSHA256: String?
    }

    let draft: IncidentDraft
    var attachmentClient: () -> FeedbackAttachmentClient = { FeedbackAttachmentClient() }
    var openFeedback: (IncidentDraft) -> Void = { ErrorFeedback.report($0) }
    var copyToPasteboard: (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }
    private let notes = NSTextView()
    private let details = NSTextView()
    private let technical = NSStackView()
    private let failureActions = NSStackView()
    private let attachmentInfo = NSTextField(wrappingLabelWithString: "")
    private let includeFile = NSButton(checkboxWithTitle: ErrorFeedback.text("Include current document"), target: nil, action: nil)
    private let revealFile = NSButton(title: ErrorFeedback.text("Review Attachment…"), target: nil, action: nil)
    private let chooseFileButton = NSButton(title: ErrorFeedback.text("Choose Another Document…"), target: nil, action: nil)
    private let includeDiagnosticsCheckbox = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
    private let shareFile = NSButton(checkboxWithTitle: ErrorFeedback.text("Share attachment download link publicly"), target: nil, action: nil)
    private var preparingAttachment = false
    private var prepareGeneration = 0
    private var uploadTask: Task<Void, Never>?
    private let submit = NSButton()
    private let deleteAttachment = NSButton()
    private var pendingConsent: ConsentSnapshot?
    private var isClosed = false
    private let status = NSTextField(wrappingLabelWithString: "")
    var onClose: (() -> Void)?

    init(draft: IncidentDraft) {
        self.draft = draft
        draft.prepareDefaultContent()
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 580, height: 700), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window); window.delegate = self; window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false; window.isFloatingPanel = false
        window.title = ErrorFeedback.text("Report This Problem"); window.minSize = NSSize(width: 540, height: 700)
        let content = NSStackView(); content.orientation = .vertical; content.alignment = .leading; content.spacing = 12; content.translatesAutoresizingMaskIntoConstraints = false
        let heading = NSTextField(wrappingLabelWithString: ErrorFeedback.text(draft.incident.kind.title)); heading.font = .boldSystemFont(ofSize: 16)
        content.addArrangedSubview(heading)
        let guidance = NSTextField(wrappingLabelWithString: ErrorFeedback.text(draft.incident.guidance)); guidance.textColor = .secondaryLabelColor
        content.addArrangedSubview(guidance)
        content.addArrangedSubview(NSTextField(labelWithString: ErrorFeedback.text("Feedback description")))
        var scrollViews: [NSScrollView] = []
        func scroll(_ view: NSTextView, height: CGFloat) -> NSScrollView {
            let scroll = NSScrollView(); scroll.documentView = view; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
            view.isRichText = false; view.isVerticallyResizable = true; view.autoresizingMask = [.width]; view.textContainer?.widthTracksTextView = true
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: height).isActive = true
            scrollViews.append(scroll)
            return scroll
        }
        notes.string = draft.notes; notes.delegate = self; notes.setAccessibilityLabel(ErrorFeedback.text("Feedback description"))
        content.addArrangedSubview(scroll(notes, height: 100))
        includeFile.target = self; includeFile.action = #selector(toggleDocument(_:)); includeFile.state = draft.includeDocument ? .on : .off
        content.addArrangedSubview(includeFile)
        shareFile.target = self; shareFile.action = #selector(toggleSharing(_:)); shareFile.state = draft.shareAttachment ? .on : .off; shareFile.isEnabled = draft.includeDocument
        content.addArrangedSubview(shareFile)
        attachmentInfo.font = .systemFont(ofSize: 11); attachmentInfo.textColor = .secondaryLabelColor; attachmentInfo.isSelectable = true
        content.addArrangedSubview(attachmentInfo)
        let attachmentActions = NSStackView()
        revealFile.target = self; revealFile.action = #selector(reviewAttachment); revealFile.isEnabled = false
        attachmentActions.addArrangedSubview(revealFile)
        chooseFileButton.target = self; chooseFileButton.action = #selector(chooseDocument)
        attachmentActions.addArrangedSubview(chooseFileButton)
        deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment"); deleteAttachment.target = self; deleteAttachment.action = #selector(revokeAttachment)
        deleteAttachment.isHidden = !hasPersistedJob()
        content.addArrangedSubview(attachmentActions)
        content.addArrangedSubview(deleteAttachment)
        let sharing = NSTextField(wrappingLabelWithString: ErrorFeedback.text("Attachments go to FluxMarkdown (t.xykong.cc), privately by default. Only maintainers can retrieve private files; GitHub shows a reference only. Enable public sharing to publish a download link. Unlinked files expire in 7 days; private files within 30 days. You can delete uploaded files here.")); sharing.font = .systemFont(ofSize: 11); sharing.textColor = .secondaryLabelColor
        content.addArrangedSubview(sharing); sharing.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        let disclosure = NSButton(title: "▸ " + ErrorFeedback.text("Diagnostic report"), target: self, action: #selector(toggleTechnical(_:)))
        disclosure.setButtonType(.pushOnPushOff); disclosure.bezelStyle = .inline; disclosure.setAccessibilityValue("collapsed")
        content.addArrangedSubview(disclosure)
        technical.orientation = .vertical; technical.alignment = .leading; technical.spacing = 8
        includeDiagnosticsCheckbox.target = self; includeDiagnosticsCheckbox.action = #selector(toggle(_:)); includeDiagnosticsCheckbox.state = draft.includeDiagnostics ? .on : .off
        technical.addArrangedSubview(includeDiagnosticsCheckbox)
        details.string = draft.incident.report; details.isEditable = false; details.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        technical.addArrangedSubview(scroll(details, height: 160)); technical.isHidden = true
        content.addArrangedSubview(technical)
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor; status.isSelectable = true
        content.addArrangedSubview(status)
        for (title, action) in [("Copy Report", #selector(copyReport)), ("Save Report…", #selector(saveReport))] {
            failureActions.addArrangedSubview(NSButton(title: ErrorFeedback.text(title), target: self, action: action))
        }
        failureActions.isHidden = true; content.addArrangedSubview(failureActions)
        let actions = NSStackView(); actions.spacing = 10
        let cancel = NSButton(title: ErrorFeedback.text("Cancel"), target: self, action: #selector(dismiss)); cancel.keyEquivalent = "\u{1b}"
        submit.title = ErrorFeedback.text(draft.includeDocument ? "Upload Attachment and Continue…" : "Continue Without Attachment…"); submit.target = self; submit.action = #selector(openPage); submit.keyEquivalent = "\r"
        actions.addArrangedSubview(cancel); actions.addArrangedSubview(submit); content.addArrangedSubview(actions)
        for text in [heading, guidance, status, attachmentInfo] { text.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        if let rootView = window.contentView {
            rootView.addSubview(content)
            for scroll in scrollViews { scroll.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
            NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 24), content.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -24), content.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 20), content.bottomAnchor.constraint(lessThanOrEqualTo: rootView.bottomAnchor, constant: -20)])
        }
        window.initialFirstResponder = notes; window.center()
        prepareAttachment()
    }
    required init?(coder: NSCoder) { nil }

    private func hasPersistedJob() -> Bool {
        do {
            return try FeedbackAttachmentJob.loadIfPresent(draft.incident.id) != nil
        } catch {
            // Corrupt/unreadable journal still occupies this incident slot; keep Delete reachable.
            return true
        }
    }

    private func currentConsentSnapshot(fingerprint: String? = nil, zipSHA256: String? = nil) -> ConsentSnapshot {
        ConsentSnapshot(
            includeDocument: draft.includeDocument,
            shareAttachment: draft.shareAttachment,
            includeDiagnostics: draft.includeDiagnostics,
            document: draft.materialContext?.document,
            mode: draft.materialContext?.mode ?? "document",
            resources: draft.attachmentResources,
            notes: notes.string,
            fingerprint: fingerprint ?? draft.attachmentFingerprint,
            zipSHA256: zipSHA256 ?? draft.attachmentZipSHA256
        )
    }

    private func matchesConsentIgnoringDigests(_ a: ConsentSnapshot, _ b: ConsentSnapshot) -> Bool {
        a.includeDocument == b.includeDocument &&
        a.shareAttachment == b.shareAttachment &&
        a.includeDiagnostics == b.includeDiagnostics &&
        a.document == b.document &&
        a.mode == b.mode &&
        a.resources == b.resources &&
        a.notes == b.notes
    }

    private func setEditingEnabled(_ enabled: Bool) {
        submit.isEnabled = enabled
        includeFile.isEnabled = enabled
        shareFile.isEnabled = enabled && draft.includeDocument
        chooseFileButton.isEnabled = enabled
        includeDiagnosticsCheckbox.isEnabled = enabled
        deleteAttachment.isEnabled = enabled
        notes.isEditable = enabled
    }

    func textDidChange(_ notification: Notification) {
        guard uploadTask == nil else { return }
        pendingConsent = nil
        draft.notes = notes.string
    }

    func updateStatus(failed: Bool) {
        failureActions.isHidden = !failed
        status.stringValue = ErrorFeedback.text(failed ? "The feedback page could not be opened. Copy or save this report and try again later." : "Opens GitHub with this error and system information. You confirm publication there.")
    }
    @objc private func toggleTechnical(_ sender: NSButton) {
        technical.isHidden = sender.state != .on; sender.title = (technical.isHidden ? "▸ " : "▾ ") + ErrorFeedback.text("Diagnostic report"); sender.setAccessibilityValue(technical.isHidden ? "collapsed" : "expanded")
        if !technical.isHidden, let window { var frame = window.frame; frame.size.height = max(frame.height, 860); window.setFrame(frame, display: true) }
    }
    @objc private func toggle(_ sender: NSButton) {
        guard uploadTask == nil else { sender.state = draft.includeDiagnostics ? .on : .off; return }
        pendingConsent = nil
        draft.includeDiagnostics = sender.state == .on
        prepareAttachment()
    }
    @objc private func dismiss() { window?.close() }

    private func prepareAttachment(consent: ConsentSnapshot? = nil) {
        guard uploadTask == nil else { return }
        submit.title = ErrorFeedback.text(draft.includeDocument ? "Upload Attachment and Continue…" : "Continue Without Attachment…")
        shareFile.isEnabled = draft.includeDocument
        guard draft.includeDocument else {
            draft.uploadedAttachment = nil; draft.uploadedAttachmentReference = nil
            attachmentInfo.stringValue = ErrorFeedback.text("Document excluded."); revealFile.isEnabled = false
            pendingConsent = nil
            if let consent, !consent.includeDocument { openFeedback(draft) }
            return
        }
        if draft.restoredUpload, let job = try? FeedbackAttachmentJob.load(draft.incident.id),
           job.document == draft.materialContext?.document,
           job.includeDiagnostics == draft.includeDiagnostics,
           (job.sharePublic ?? false) == draft.shareAttachment,
           (!draft.includeDiagnostics || job.notes == notes.string),
           FileManager.default.fileExists(atPath: job.zip.path) {
            draft.attachmentURL = job.zip
            draft.attachmentFingerprint = job.fingerprint
            draft.attachmentZipSHA256 = job.zipSHA256
            attachmentInfo.stringValue = draft.documentName + " · " + ErrorFeedback.text(job.receipt == nil ? "ZIP ready locally; not uploaded." : "A previous upload is saved. Continue to verify its receipt.")
            revealFile.isEnabled = true
            if let consent {
                let live = currentConsentSnapshot(fingerprint: job.fingerprint, zipSHA256: job.zipSHA256)
                if matchesConsentIgnoringDigests(consent, live) {
                    uploadAttachment(job.zip, consent: live)
                }
            }
            return
        }
        if preparingAttachment {
            if let consent { pendingConsent = consent }
            return
        }
        preparingAttachment = true
        pendingConsent = consent
        prepareGeneration += 1
        let capturedGeneration = prepareGeneration
        revealFile.isEnabled = false
        attachmentInfo.stringValue = ErrorFeedback.text("Preparing current document…")
        draft.notes = notes.string
        let snapshot = IncidentDraft(draft.incident)
        snapshot.notes = draft.notes
        snapshot.includeDiagnostics = draft.includeDiagnostics
        snapshot.materialContext = draft.materialContext
        snapshot.attachmentResources = draft.attachmentResources
        let snapshotConsent = currentConsentSnapshot(fingerprint: nil, zipSHA256: nil)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try snapshot.prepareDocumentAttachment() }
            DispatchQueue.main.async {
                guard let self, !self.isClosed else { return }
                self.preparingAttachment = false
                let requestedConsent = self.pendingConsent
                self.pendingConsent = nil
                guard self.uploadTask == nil else { return }
                guard self.draft.includeDocument else {
                    self.attachmentInfo.stringValue = ErrorFeedback.text("Document excluded."); self.revealFile.isEnabled = false
                    return
                }
                let liveConsent = self.currentConsentSnapshot(
                    fingerprint: snapshot.attachmentFingerprint,
                    zipSHA256: snapshot.attachmentZipSHA256
                )
                let contentChanged = self.prepareGeneration != capturedGeneration ||
                    self.draft.materialContext?.document != snapshot.materialContext?.document ||
                    self.draft.materialContext?.mode != snapshot.materialContext?.mode ||
                    self.draft.attachmentResources != snapshot.attachmentResources ||
                    self.draft.includeDiagnostics != snapshot.includeDiagnostics ||
                    (self.draft.includeDiagnostics && self.notes.string != snapshot.notes)
                if contentChanged {
                    // Never carry a pre-edit Continue intent across changed document/diagnostics/sharing.
                    let unchangedConsent: ConsentSnapshot? = requestedConsent.flatMap {
                        self.matchesConsentIgnoringDigests($0, liveConsent) ? $0 : nil
                    }
                    self.prepareAttachment(consent: unchangedConsent)
                    return
                }
                switch result {
                case .success(let url):
                    self.draft.attachmentURL = url
                    self.draft.attachmentFingerprint = snapshot.attachmentFingerprint
                    self.draft.attachmentZipSHA256 = snapshot.attachmentZipSHA256
                    self.attachmentInfo.stringValue = self.draft.documentName + " · " + ErrorFeedback.text("ZIP ready locally; not uploaded.")
                    self.revealFile.isEnabled = true
                    // Only proceed automatically if the exact consent snapshot (including visibility & notes) is unchanged.
                    if let requestedConsent,
                       self.matchesConsentIgnoringDigests(requestedConsent, liveConsent),
                       self.matchesConsentIgnoringDigests(snapshotConsent, liveConsent) {
                        self.uploadAttachment(url, consent: liveConsent)
                    }
                case .failure:
                    self.draft.attachmentURL = nil
                    self.draft.attachmentFingerprint = nil
                    self.draft.attachmentZipSHA256 = nil
                    self.attachmentInfo.stringValue = ErrorFeedback.text("Current document unavailable. Choose a document or uncheck its attachment to continue.")
                    self.revealFile.isEnabled = false
                }
            }
        }
    }

    private func uploadAttachment(_ url: URL, consent: ConsentSnapshot) {
        guard uploadTask == nil else { return }
        guard matchesConsentIgnoringDigests(consent, currentConsentSnapshot()) else { return }
        draft.notes = consent.notes
        let job: FeedbackAttachmentJob
        do {
            job = try FeedbackAttachmentJob.prepare(draft, zip: url)
        } catch FeedbackAttachmentError.tampered {
            deleteAttachment.isHidden = !hasPersistedJob()
            status.stringValue = ErrorFeedback.text("Uploaded attachment does not match the reviewed file. Delete it or re-prepare before continuing.")
            return
        } catch {
            deleteAttachment.isHidden = !hasPersistedJob()
            status.stringValue = ErrorFeedback.text("Could not prepare upload. Delete the previous uploaded attachment before changing it, or exclude the file to continue.")
            return
        }
        guard let expectedSHA = job.zipSHA256,
              (job.sharePublic ?? false) == consent.shareAttachment,
              job.includeDiagnostics == consent.includeDiagnostics,
              job.document == (consent.document ?? "") else {
            deleteAttachment.isHidden = !hasPersistedJob()
            status.stringValue = ErrorFeedback.text("Could not prepare upload. Delete the previous uploaded attachment before changing it, or exclude the file to continue.")
            return
        }
        pendingConsent = nil
        deleteAttachment.isHidden = false
        setEditingEnabled(false)
        attachmentInfo.stringValue = ErrorFeedback.text("Uploading and verifying attachment…")
        let client = self.attachmentClient()
        let key = job.key
        let incidentID = job.incident.id
        let sharePublic = consent.shareAttachment
        uploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.uploadTask = nil
                self.setEditingEnabled(true)
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
            }
            do {
                let receipt = try await FeedbackAttachmentCoordinator.shared.upload(
                    incident: incidentID,
                    expectedKey: key,
                    expectedSHA256: expectedSHA,
                    sharePublic: sharePublic,
                    client: client
                )
                guard !self.isClosed, !Task.isCancelled else { return }
                let live = self.currentConsentSnapshot(fingerprint: job.fingerprint, zipSHA256: expectedSHA)
                guard self.matchesConsentIgnoringDigests(consent, live),
                      live.includeDocument else {
                    self.status.stringValue = ErrorFeedback.text("Attachment uploaded. Your edits changed; delete the uploaded attachment before replacing it, or continue without a file.")
                    return
                }
                self.draft.attachmentURL = job.zip
                self.draft.attachmentFingerprint = job.fingerprint
                self.draft.attachmentZipSHA256 = expectedSHA
                self.draft.uploadedAttachment = receipt.visibility == "public" && sharePublic ? receipt.url : nil
                self.draft.uploadedAttachmentReference = receipt.visibility == "private" ? receipt.reference : nil
                self.attachmentInfo.stringValue = ErrorFeedback.text(receipt.visibility == "private" ? "Attachment submitted privately; only maintainers can retrieve it." : "Attachment uploaded and download verified.")
                self.openFeedback(self.draft)
            } catch FeedbackAttachmentError.tampered {
                guard !self.isClosed else { return }
                self.status.stringValue = ErrorFeedback.text("Uploaded attachment does not match the reviewed file. Delete it or re-prepare before continuing.")
            } catch {
                guard !self.isClosed else { return }
                self.status.stringValue = ErrorFeedback.text("Attachment upload or verification failed. Your draft is saved. Retry, or uncheck the attachment to continue.")
            }
        }
    }

    @objc private func revokeAttachment() {
        guard uploadTask == nil else { return }
        pendingConsent = nil
        setEditingEnabled(false)
        let client = self.attachmentClient()
        let incidentID = draft.incident.id
        uploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.uploadTask = nil
                self.setEditingEnabled(true)
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
            }
            do {
                try await FeedbackAttachmentCoordinator.shared.revoke(incident: incidentID, client: client)
                self.draft.uploadedAttachment = nil
                self.draft.uploadedAttachmentReference = nil
                self.draft.restoredUpload = false
                self.deleteAttachment.isHidden = true
                self.attachmentInfo.stringValue = ErrorFeedback.text("Uploaded attachment deleted.")
            } catch {
                self.status.stringValue = ErrorFeedback.text("Could not delete attachment. Keep this window and retry.")
            }
        }
    }
    @objc private func toggleSharing(_ sender: NSButton) {
        guard uploadTask == nil else { sender.state = draft.shareAttachment ? .on : .off; return }
        pendingConsent = nil
        draft.shareAttachment = sender.state == .on
        draft.uploadedAttachment = nil; draft.uploadedAttachmentReference = nil
        prepareAttachment()
    }
    @objc private func toggleDocument(_ sender: NSButton) {
        guard uploadTask == nil else { sender.state = draft.includeDocument ? .on : .off; return }
        pendingConsent = nil
        draft.includeDocument = sender.state == .on
        prepareAttachment()
    }
    @objc private func reviewAttachment() { if let url = draft.attachmentURL { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
    @objc private func chooseDocument() {
        guard uploadTask == nil else { return }
        pendingConsent = nil
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        let extensions = ["md", "markdown", "mdown", "mdx", "rmd", "qmd", "mdoc", "mdc", "mmd", "livemd", "mkd", "mkdn", "mkdown", "mdwn", "txt", "tsv"]
        var types = extensions.compactMap { UTType(filenameExtension: $0) }
        types.append(.plainText)
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url else { return }
        applyChosenDocument(url)
    }

    /// Exposed internally for unit testing failed replacement selection without a modal open panel.
    func applyChosenDocument(_ url: URL) {
        guard uploadTask == nil else { return }
        pendingConsent = nil
        prepareGeneration += 1
        do {
            let snapshot = try FeedbackReproduction.document(url)
            draft.materialContext = .captured(document: snapshot.source, url: url, first: nil, last: nil)
            draft.includeDocument = true
            draft.restoredUpload = false
            draft.attachmentResources = []
            draft.attachmentURL = nil
            draft.attachmentFingerprint = nil
            draft.attachmentZipSHA256 = nil
            includeFile.state = .on
            prepareAttachment()
        } catch {
            // Clear the previous selection so a failed replacement can never silently upload stale material.
            draft.materialContext = nil
            draft.includeDocument = false
            draft.restoredUpload = false
            draft.attachmentResources = []
            draft.attachmentURL = nil
            draft.attachmentFingerprint = nil
            draft.attachmentZipSHA256 = nil
            draft.uploadedAttachment = nil
            draft.uploadedAttachmentReference = nil
            includeFile.state = .off
            shareFile.isEnabled = false
            revealFile.isEnabled = false
            submit.title = ErrorFeedback.text("Continue Without Attachment…")
            attachmentInfo.stringValue = ErrorFeedback.text("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample.")
        }
    }

    @objc private func openPage() {
        guard uploadTask == nil else { return }
        draft.notes = notes.string
        let consent = currentConsentSnapshot()
        prepareAttachment(consent: consent)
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
        let panel = NSSavePanel(); panel.nameFieldStringValue = "FluxMarkdown-report.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try draft.report.write(to: url, atomically: true, encoding: .utf8) }
        catch { status.stringValue = ErrorFeedback.text("Could not save the report. You can copy it instead.") }
    }
    func windowWillClose(_ notification: Notification) {
        isClosed = true
        pendingConsent = nil
        uploadTask?.cancel()
        draft.notes = notes.string
        onClose?()
    }
}
