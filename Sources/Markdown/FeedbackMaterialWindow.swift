import AppKit

/// Optional content-sharing UI. Nothing is uploaded by package preparation.
final class FeedbackMaterialWindow: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    struct MaterialSlot: Equatable {
        var text: String
        var originalURL: URL?
        var provenance: String
        var displayName: String?
        var resources: [URL]
    }

    /// Arbitrates ZIP cancellation against the final atomic write so a cancelled operation
    /// never overwrites an existing file and a committed write is reported accurately (H10-48).
    private final class ZIPCommitArbiter: @unchecked Sendable {
        enum State {
            case running
            case committing
            case committed
            case cancelled
        }
        private let lock = NSLock()
        private var state: State = .running
        var isCancelled: Bool {
            lock.lock(); defer { lock.unlock() }; return state == .cancelled
        }
        var didCommit: Bool {
            lock.lock(); defer { lock.unlock() }; return state == .committed
        }
        func tryBeginCommit() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard state == .running else { return false }
            state = .committing
            return true
        }
        func markCommitted() {
            lock.lock(); defer { lock.unlock() }
            if state == .committing { state = .committed }
        }
        @discardableResult
        func tryCancelBeforeCommit() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard state == .running else { return false }
            state = .cancelled
            return true
        }
    }

    private struct PreservedMaterialState {
        var sampleSlot: MaterialSlot
        var documentSlot: MaterialSlot?
        var previousDocumentSlot: MaterialSlot?
        var activeModeIndex: Int
        var includeDiagnostics: Bool
        var diagnosticsEditRevision: UInt64
        var explicitDiagnosticsChoice: Bool
        var customDiagnostics: String?
        var notes: String
        var textEditRevision: UInt64
    }

    private static var retained: [UUID: FeedbackMaterialWindow] = [:]
    private static var preservedStates: [UUID: PreservedMaterialState] = [:]
    private static var preservedOrder: [UUID] = []
    let draft: IncidentDraft
    var reportHandler: (IncidentDraft) -> Void = { ErrorFeedback.report($0, review: true) }
    var compressorURL = URL(fileURLWithPath: "/usr/bin/ditto")
    /// Injectable provider for live parent general-draft synchronization (H10-02).
    var liveParentDraftProvider: ((UUID) -> IncidentDraft?)?

    private let source = NSTextView()
    private let mode = NSPopUpButton()
    private let include = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
    private let saveButton = NSButton(title: ErrorFeedback.text("Save Reproduction ZIP…"), target: nil, action: nil)
    private let showZIPButton = NSButton(title: ErrorFeedback.text("Show ZIP in Finder"), target: nil, action: nil)
    private let openPageButton = NSButton(title: ErrorFeedback.text("Open Feedback Page"), target: nil, action: nil)
    private let restoreDocumentButton = NSButton(title: ErrorFeedback.text("Restore Previous Document"), target: nil, action: nil)
    private let reportFailureButton = NSButton(title: ErrorFeedback.text("Report This Problem"), target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private let files = NSTextField(wrappingLabelWithString: "")
    private var lastFailureIncident: ErrorIncident?
    private(set) var packageURL: URL?
    private var packageSelectionRevision: UInt64 = 0
    private var sampleSlot: MaterialSlot
    private var documentSlot: MaterialSlot?
    private var previousDocumentSlot: MaterialSlot?
    private var activeModeIndex = 0
    private var zipCommitArbiter: ZIPCommitArbiter?
    private var zipOperationRevision: UInt64 = 0
    private var resourceSelectionRevision: UInt64 = 0
    private var handoffRevision: UInt64 = 0
    private final class FlippedDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    /// Computes initial and minimum window sizes that always fit inside short displays (e.g. 720pt height)
    /// while leaving the full form reachable inside an outer scroll container (H8-29).
    static func fittedWindowGeometry(forVisibleFrame visibleFrame: NSRect) -> (initialSize: NSSize, minSize: NSSize) {
        let maxW = max(520, floor(visibleFrame.width - 40))
        let maxH = max(440, floor(visibleFrame.height - 40))
        let minW = min(640, maxW)
        let minH = min(480, maxH)
        let initW = min(780, maxW)
        let initH = min(780, maxH)
        return (
            initialSize: NSSize(width: max(initW, minW), height: max(initH, minH)),
            minSize: NSSize(width: minW, height: minH)
        )
    }

    private var isChoosingDocument = false
    private var activeDocumentChooseToken: UInt64 = 0
    private var busyDocumentStatusToken: UInt64?
    private var isClosed = false
    /// Test hook to simulate slow async document reads in `chooseDocument` (H6-05).
    var documentReaderForTesting: ((URL) throws -> FeedbackReproduction.Snapshot)?

    private var activeSlot: MaterialSlot? {
        if activeModeIndex == 1 { return documentSlot }
        return sampleSlot
    }

    var currentResourcesForTesting: [URL] { activeSlot?.resources ?? [] }
    var sampleTextForTesting: String { sampleSlot.text }
    var editorTextForTesting: String { source.string }
    var includeDiagnosticsStateForTesting: Bool { include.state == .on }
    var statusTextForTesting: String { status.stringValue }
    var isSaveEnabledForTesting: Bool { saveButton.isEnabled }
    var isShowZIPEnabledForTesting: Bool { showZIPButton.isEnabled }
    var isOpenPageEnabledForTesting: Bool { openPageButton.isEnabled }
    var isChoosingDocumentForTesting: Bool { isChoosingDocument }
    var canRestorePreviousDocumentForTesting: Bool { !restoreDocumentButton.isHidden && previousDocumentSlot != nil }
    var isReportFailureVisibleForTesting: Bool { !reportFailureButton.isHidden && lastFailureIncident != nil }
    var lastFailureIncidentForTesting: ErrorIncident? { lastFailureIncident }
    func clickReportFailureForTesting() { reportLastFailure() }
    static var retainedCountForTesting: Int { retained.count }
    static func resetRetainedAndPreservedForTesting() {
        retained.removeAll()
        preservedStates.removeAll()
        preservedOrder.removeAll()
    }

    /// Synchronizes an already-open materials window immediately when its parent general report edits
    /// notes, redacts diagnostics, or toggles diagnostics off (H10-02).
    static func syncLiveParentDraftIfOpen(_ snapshot: IncidentDraft) {
        retained[snapshot.incident.id]?.sync(from: snapshot)
    }

    private func preserveSlotsForIncident() {
        commitCurrentEditorText()
        let id = draft.incident.id
        Self.preservedStates[id] = PreservedMaterialState(
            sampleSlot: sampleSlot,
            documentSlot: documentSlot,
            previousDocumentSlot: previousDocumentSlot,
            activeModeIndex: activeModeIndex,
            includeDiagnostics: draft.includeDiagnostics,
            diagnosticsEditRevision: draft.diagnosticsEditRevision,
            explicitDiagnosticsChoice: draft.explicitDiagnosticsChoice,
            customDiagnostics: draft.customDiagnostics,
            notes: draft.notes,
            textEditRevision: draft.textEditRevision
        )
        Self.preservedOrder.removeAll { $0 == id }
        Self.preservedOrder.append(id)
        if Self.preservedOrder.count > 64 {
            let evicted = Self.preservedOrder.removeFirst()
            Self.preservedStates.removeValue(forKey: evicted)
        }
    }

    static func show(_ draft: IncidentDraft) {
        if let existing = retained[draft.incident.id] {
            existing.isClosed = false
            existing.sync(from: draft)
            existing.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        // Only evict genuinely closed windows (never miniaturized or hidden live windows) and
        // preserve their edited slots in an incident-scoped archive before eviction (H10-50).
        if retained.count >= 20,
           let victim = retained.first(where: {
               $0.value.isClosed && $0.value.window?.isVisible != true && $0.value.window?.isMiniaturized != true
           }) {
            victim.value.preserveSlotsForIncident()
            retained.removeValue(forKey: victim.key)
        }
        let controller = FeedbackMaterialWindow(draft)
        retained[draft.incident.id] = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    init(_ draft: IncidentDraft) {
        self.draft = draft
        self.handoffRevision = draft.materialRevision
        if let preserved = Self.preservedStates[draft.incident.id] {
            self.sampleSlot = preserved.sampleSlot
            self.documentSlot = preserved.documentSlot
            self.previousDocumentSlot = preserved.previousDocumentSlot
            self.activeModeIndex = preserved.activeModeIndex
            if preserved.diagnosticsEditRevision > draft.diagnosticsEditRevision {
                draft.includeDiagnostics = preserved.includeDiagnostics
                draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
                draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
                draft.customDiagnostics = preserved.customDiagnostics
            }
            if preserved.textEditRevision > draft.textEditRevision {
                draft.notes = preserved.notes
                draft.textEditRevision = preserved.textEditRevision
            }
        } else {
            self.sampleSlot = MaterialSlot(
                text: draft.materialContext?.sample ?? "",
                originalURL: nil,
                provenance: "user-edited-sample",
                displayName: "sample.md",
                resources: []
            )
            if let doc = draft.materialContext?.document {
                self.documentSlot = MaterialSlot(
                    text: doc,
                    originalURL: draft.materialContext?.originalURL,
                    provenance: draft.materialContext?.provenance ?? "captured-render-input",
                    displayName: draft.materialContext?.displayName ?? draft.materialContext?.originalURL?.lastPathComponent ?? "document.md",
                    resources: draft.attachmentResources
                )
                self.activeModeIndex = (draft.materialContext?.mode == "sample") ? 0 : 1
            } else {
                self.documentSlot = nil
                self.activeModeIndex = 0
            }
        }

        let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let geometry = Self.fittedWindowGeometry(forVisibleFrame: visibleFrame)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: geometry.initialSize),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.delegate = self
        window.minSize = geometry.minSize
        window.title = ErrorFeedback.text("Attach Reproduction Materials…")
        window.isReleasedWhenClosed = false

        let outerScroll = NSScrollView()
        outerScroll.hasVerticalScroller = true
        outerScroll.hasHorizontalScroller = false
        outerScroll.drawsBackground = false
        outerScroll.borderType = .noBorder
        outerScroll.translatesAutoresizingMaskIntoConstraints = false

        let documentContainer = FlippedDocumentView()
        documentContainer.translatesAutoresizingMaskIntoConstraints = false
        outerScroll.documentView = documentContainer

        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10; stack.translatesAutoresizingMaskIntoConstraints = false
        let disclosure = NSTextField(wrappingLabelWithString: ErrorFeedback.text("Choose a sample or the complete document. Contents and selected resources may be public on GitHub. Review them before attaching. Creating a ZIP does not upload it."))
        stack.addArrangedSubview(disclosure)
        disclosure.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        mode.addItems(withTitles: [ErrorFeedback.text("Failed fragment"), ErrorFeedback.text("Complete document")]); mode.target = self; mode.action = #selector(changeMaterialMode)
        mode.selectItem(at: activeModeIndex)
        stack.addArrangedSubview(mode)
        let chooseRow = NSStackView(views: [
            NSButton(title: ErrorFeedback.text("Choose Document…"), target: self, action: #selector(chooseDocument)),
            restoreDocumentButton
        ])
        restoreDocumentButton.target = self
        restoreDocumentButton.action = #selector(restorePreviousDocument)
        restoreDocumentButton.isHidden = true
        stack.addArrangedSubview(chooseRow)
        let scroll = NSScrollView(); scroll.documentView = source; scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        source.isRichText = false; source.isVerticallyResizable = true; source.autoresizingMask = [.width]; source.textContainer?.widthTracksTextView = true
        source.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        source.delegate = self
        source.setAccessibilityLabel(ErrorFeedback.text("Reproduction content"))
        source.string = activeSlot?.text ?? ""
        stack.addArrangedSubview(scroll)
        let editorMinHeight = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140)
        let editorPreferredHeight = scroll.heightAnchor.constraint(equalToConstant: 220)
        editorPreferredHeight.priority = .defaultLow
        NSLayoutConstraint.activate([editorMinHeight, editorPreferredHeight, scroll.widthAnchor.constraint(equalTo: stack.widthAnchor)])
        include.target = self; include.action = #selector(toggleIncludeDiagnostics)
        include.state = draft.includeDiagnostics ? .on : .off; stack.addArrangedSubview(include)
        let resourceActions = NSStackView(views: [NSButton(title: ErrorFeedback.text("Choose Referenced Resources…"), target: self, action: #selector(chooseResources)), NSButton(title: ErrorFeedback.text("Remove Resources"), target: self, action: #selector(removeResources))]); stack.addArrangedSubview(resourceActions)
        files.isSelectable = true; stack.addArrangedSubview(files); files.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        status.isSelectable = true; stack.addArrangedSubview(status); status.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        reportFailureButton.target = self
        reportFailureButton.action = #selector(reportLastFailure)
        reportFailureButton.isHidden = true
        stack.addArrangedSubview(reportFailureButton)
        saveButton.target = self; saveButton.action = #selector(saveZIP)
        showZIPButton.target = self; showZIPButton.action = #selector(showZIP)
        openPageButton.target = self; openPageButton.action = #selector(openPage)
        let actions = NSStackView(views: [saveButton, showZIPButton, openPageButton]); actions.orientation = .vertical; actions.alignment = .leading; stack.addArrangedSubview(actions)
        let instructions = NSTextField(wrappingLabelWithString: ErrorFeedback.text("Click Open Feedback Page to review your document in the feedback dialog, then upload it to FluxMarkdown’s attachment service before continuing to GitHub."))
        stack.addArrangedSubview(instructions); instructions.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        documentContainer.addSubview(stack)
        window.contentView!.addSubview(outerScroll)
        NSLayoutConstraint.activate([
            outerScroll.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor),
            outerScroll.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor),
            outerScroll.topAnchor.constraint(equalTo: window.contentView!.topAnchor),
            outerScroll.bottomAnchor.constraint(equalTo: window.contentView!.bottomAnchor),
            documentContainer.widthAnchor.constraint(equalTo: outerScroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: documentContainer.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: documentContainer.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: documentContainer.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: documentContainer.bottomAnchor, constant: -20)
        ])
        updateActionAvailability(); updateFiles(); window.center()
    }
    required init?(coder: NSCoder) { nil }

    private func recordOperationFailure(_ incident: ErrorIncident) {
        lastFailureIncident = incident
        reportFailureButton.isHidden = false
    }

    private func clearOperationFailure() {
        lastFailureIncident = nil
        reportFailureButton.isHidden = true
    }

    @objc private func reportLastFailure() {
        guard let incident = lastFailureIncident else { return }
        let failureDraft = IncidentDraft(incident)
        // Never include the selected material automatically when reporting a material-handling error (H10-49).
        failureDraft.includeDocument = false
        failureDraft.materialContext = nil
        reportHandler(failureDraft)
    }

    private func invalidatePendingZIP(clearStatusMessage: Bool = true) {
        let hadActiveOrPreparedZIP = (zipCommitArbiter != nil) || (packageURL != nil)
        zipOperationRevision &+= 1
        zipCommitArbiter?.tryCancelBeforeCommit()
        zipCommitArbiter = nil
        packageURL = nil
        packageSelectionRevision = 0
        updateActionAvailability()
        if clearStatusMessage && hadActiveOrPreparedZIP {
            status.stringValue = ErrorFeedback.text("Selection changed. Save a new ZIP before attaching it on GitHub.")
        }
    }

    private func updateActionAvailability() {
        let busy = isChoosingDocument || isValidatingResources
        let hasSelection = activeSlot != nil && !busy
        saveButton.isEnabled = hasSelection && zipCommitArbiter == nil
        openPageButton.isEnabled = hasSelection
        showZIPButton.isEnabled = !busy && packageURL != nil && packageSelectionRevision == resourceSelectionRevision
        // Keep Restore Previous Document available whenever a prior edited document is saved,
        // including across mode switches and cancelled pickers (H09).
        restoreDocumentButton.isHidden = (previousDocumentSlot == nil) || isChoosingDocument
    }

    private func clearBusyDocumentStatus(forToken token: UInt64? = nil) {
        guard let activeToken = busyDocumentStatusToken else { return }
        if let token, activeToken != token { return }
        busyDocumentStatusToken = nil
        if status.stringValue == ErrorFeedback.text("Preparing current document…") {
            status.stringValue = ""
        }
    }

    func textDidChange(_ notification: Notification) {
        resourceSelectionRevision &+= 1
        // Detach any obsolete slow-volume resource validation immediately on selection edit (H10-47).
        validatingResourceSelectionRevision = nil
        // Abandoning an in-flight document load via text edit clears its busy status and re-enables actions (H8-27).
        if isChoosingDocument {
            isChoosingDocument = false
            clearBusyDocumentStatus()
        }
        // After a failed document replacement (documentSlot == nil), pasting or typing into the
        // editor must NEVER silently overwrite a non-empty existing sample (H9-37):
        // - If `sampleSlot.text` is empty, route into sample mode so Save/Open immediately work.
        // - If `sampleSlot.text` already has user content, create a separate fallback draft in
        //   `documentSlot` so BOTH `sampleSlot` AND `previousDocumentSlot` stay recoverable!
        if activeModeIndex == 1 && documentSlot == nil && !source.string.isEmpty {
            if sampleSlot.text.isEmpty {
                sampleSlot.text = source.string
                activeModeIndex = 0
                mode.selectItem(at: 0)
                status.stringValue = ""
            } else {
                documentSlot = MaterialSlot(
                    text: source.string,
                    originalURL: nil,
                    provenance: "user-edited-fallback-sample",
                    displayName: "sample.md",
                    resources: []
                )
                status.stringValue = ErrorFeedback.text("Kept your existing fragment separately. Switch to Failed fragment to view it, or Restore Previous Document.")
            }
            updateActionAvailability()
            updateFiles()
        } else {
            commitCurrentEditorText()
        }
        invalidatePendingZIP()
    }

    @objc private func toggleIncludeDiagnostics() {
        draft.includeDiagnostics = include.state == .on
        draft.diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: draft.incident.id)
        draft.explicitDiagnosticsChoice = true
        invalidatePendingZIP()
    }

    /// Exposed internally for testing explicit diagnostics opt-out/opt-in in the materials window (H02).
    func setIncludeDiagnosticsForTesting(_ enabled: Bool) {
        include.state = enabled ? .on : .off
        toggleIncludeDiagnostics()
    }

    /// Pulls latest edits from the live parent general report (if open) before packaging or handoff (H10-02).
    @discardableResult
    func syncFromLiveParent() -> Bool {
        let provider = liveParentDraftProvider ?? ErrorFeedback.liveGeneralDraftSnapshotProvider
        guard let latest = provider?(draft.incident.id) else { return false }
        return syncWithOutcome(from: latest)
    }

    /// Synchronizes edits and diagnostic privacy selection when re-opening a retained material window
    /// without rewinding newer explicit choices or losing newer general-form notes (H9-35, H9-36, H10-02).
    func sync(from incoming: IncidentDraft) {
        _ = syncWithOutcome(from: incoming)
    }

    @discardableResult
    private func syncWithOutcome(from incoming: IncidentDraft) -> Bool {
        var changed = false
        if incoming.textEditRevision > draft.textEditRevision ||
            (draft.textEditRevision == 0 && incoming.textEditRevision == 0 && incoming.notes != draft.notes && !incoming.notes.isEmpty) {
            if draft.notes != incoming.notes || draft.textEditRevision != incoming.textEditRevision {
                draft.notes = incoming.notes
                draft.textEditRevision = max(draft.textEditRevision, incoming.textEditRevision)
                changed = true
            }
        }
        let shouldAdoptDiagnostics: Bool
        if incoming.diagnosticsEditRevision > draft.diagnosticsEditRevision {
            shouldAdoptDiagnostics = true
        } else if incoming.diagnosticsEditRevision < draft.diagnosticsEditRevision {
            shouldAdoptDiagnostics = false
        } else if draft.explicitDiagnosticsChoice {
            // Preserve the materials window's own explicit choice when parent snapshot is no newer (H9-35).
            shouldAdoptDiagnostics = false
        } else {
            shouldAdoptDiagnostics = incoming.explicitDiagnosticsChoice
                || (incoming.includeDiagnostics != draft.includeDiagnostics)
                || (incoming.customDiagnostics != draft.customDiagnostics)
        }
        if shouldAdoptDiagnostics {
            if draft.includeDiagnostics != incoming.includeDiagnostics ||
                draft.customDiagnostics != incoming.customDiagnostics ||
                draft.diagnosticsEditRevision != incoming.diagnosticsEditRevision {
                draft.includeDiagnostics = incoming.includeDiagnostics
                draft.customDiagnostics = incoming.customDiagnostics
                draft.diagnosticsEditRevision = max(draft.diagnosticsEditRevision, incoming.diagnosticsEditRevision)
                draft.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice || incoming.explicitDiagnosticsChoice
                changed = true
            }
        }
        include.state = draft.includeDiagnostics ? .on : .off
        if changed {
            invalidatePendingZIP()
        }
        return changed
    }

    private func commitCurrentEditorText() {
        if activeModeIndex == 1 {
            if var doc = documentSlot {
                doc.text = source.string
                documentSlot = doc
            }
        } else {
            sampleSlot.text = source.string
        }
    }

    /// Exposed internally for deterministic testing of sample edits before choosing a document.
    func setEditorTextForTesting(_ text: String) {
        source.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: source))
    }

    @objc private func changeMaterialMode() {
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        // Switching active mode detaches any obsolete slow-volume resource validation (H10-47).
        validatingResourceSelectionRevision = nil
        if isChoosingDocument {
            isChoosingDocument = false
            clearBusyDocumentStatus()
        }
        invalidatePendingZIP()
        if mode.indexOfSelectedItem == 1 {
            if let doc = documentSlot {
                activeModeIndex = 1
                source.string = doc.text
            } else {
                // Keep sample mode active with preserved sample text if user cancels the picker,
                // and keep previousDocumentSlot available for Restore Previous Document (H09).
                mode.selectItem(at: 0)
                activeModeIndex = 0
                source.string = sampleSlot.text
                chooseDocument()
            }
        } else {
            activeModeIndex = 0
            source.string = sampleSlot.text
        }
        updateActionAvailability()
        updateFiles()
    }

    /// Exposed internally for unit testing document replacement and mode switching without modal dialogs.
    func selectMode(_ index: Int) {
        mode.selectItem(at: index)
        changeMaterialMode()
    }

    @objc func restorePreviousDocument() {
        guard let previous = previousDocumentSlot else { return }
        // Commit any unsaved edits in the currently active sample/editor before restoring the prior document (H5-07).
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        validatingResourceSelectionRevision = nil
        isChoosingDocument = false
        clearBusyDocumentStatus()
        // Swap instead of discarding `documentSlot` so a newly pasted fallback draft stays recoverable (H10-46).
        let displacedDocument = documentSlot
        documentSlot = previous
        previousDocumentSlot = displacedDocument
        activeModeIndex = 1
        mode.selectItem(at: 1)
        source.string = previous.text
        clearOperationFailure()
        invalidatePendingZIP(clearStatusMessage: false)
        status.stringValue = ""
        updateActionAvailability()
        updateFiles()
    }

    private func commitChosenDocumentResult(_ result: Result<FeedbackReproduction.Snapshot, Error>, url: URL) {
        switch result {
        case .success(let snapshot):
            previousDocumentSlot = nil
            documentSlot = MaterialSlot(
                text: snapshot.source,
                originalURL: url,
                provenance: "selected-at-report-time",
                displayName: url.lastPathComponent,
                resources: []
            )
            activeModeIndex = 1
            mode.selectItem(at: 1)
            source.string = snapshot.source
            clearOperationFailure()
            status.stringValue = ErrorFeedback.text("This is the file selected now, not a verified snapshot from the failure.")
            updateActionAvailability()
            updateFiles()
        case .failure(let error):
            // Preserve the previous edited document for explicit restore, clear active selection
            // so Save ZIP and Open Feedback Page cannot act on stale material after a failed replacement.
            if let existing = documentSlot {
                previousDocumentSlot = existing
            }
            documentSlot = nil
            activeModeIndex = 1
            mode.selectItem(at: 1)
            source.string = ""
            status.stringValue = ErrorFeedback.text("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample.")
            // Capture safe material-read incident without attaching the failed document (H10-49).
            let incident = ErrorFeedback.capture(
                DocumentOpenSupport.failureKind(for: error),
                error: error,
                reason: DocumentOpenSupport.failureReason(for: error, url: url),
                stage: "material-read"
            )
            recordOperationFailure(incident)
            updateActionAvailability()
            updateFiles()
        }
    }

    /// Exposed internally for unit testing complete replacement of document slot without NSOpenPanel.
    func applyChosenDocument(_ url: URL) {
        // Preserve any unsaved edits made in the currently visible sample/document slot BEFORE replacing the editor!
        commitCurrentEditorText()
        resourceSelectionRevision &+= 1
        validatingResourceSelectionRevision = nil
        invalidatePendingZIP(clearStatusMessage: false)
        commitChosenDocumentResult(Result { try FeedbackReproduction.document(url) }, url: url)
    }

    /// Exposed internally for deterministic testing of async document replacement races (H6-05).
    func beginChooseDocumentForTesting(_ url: URL) {
        beginChooseDocument(url)
    }

    private func beginChooseDocument(_ url: URL) {
        // Read user-chosen replacement document off the main thread so slow volumes cannot freeze
        // the window (H5-12), while disabling Save/Open/ShowZIP and binding every in-flight ZIP to
        // the exact selection revision so old content can never be handed off or kept as current ZIP (H6-05).
        commitCurrentEditorText()
        isChoosingDocument = true
        validatingResourceSelectionRevision = nil
        activeDocumentChooseToken &+= 1
        let chooseToken = activeDocumentChooseToken
        busyDocumentStatusToken = chooseToken
        resourceSelectionRevision &+= 1
        let capturedRev = resourceSelectionRevision
        invalidatePendingZIP(clearStatusMessage: false)
        updateActionAvailability()
        status.stringValue = ErrorFeedback.text("Preparing current document…")
        let reader = documentReaderForTesting ?? { try FeedbackReproduction.document($0) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try reader(url) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeDocumentChooseToken == chooseToken else { return }
                self.isChoosingDocument = false
                self.clearBusyDocumentStatus(forToken: chooseToken)
                guard !self.isClosed, self.resourceSelectionRevision == capturedRev else {
                    self.updateActionAvailability()
                    return
                }
                self.invalidatePendingZIP(clearStatusMessage: false)
                self.commitChosenDocumentResult(result, url: url)
            }
        }
    }

    /// Shared allowed extensions for replacement document picking, including all supported Markdown/diagram formats (H10-51).
    static var allowedDocumentFileExtensions: [String] {
        Array(Set(DocumentContentTypes.supportedExtensions).union(["txt"])).sorted()
    }

    @objc private func chooseDocument() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedFileTypes = Self.allowedDocumentFileExtensions
        guard panel.runModal() == .OK, let url = panel.url else { return }
        beginChooseDocument(url)
    }

    /// Tracks the in-flight async resource validation revision so package/handoff actions wait
    /// until validation settles instead of handing off stale resources (H7-11).
    private var validatingResourceSelectionRevision: UInt64?
    var isValidatingResources: Bool { validatingResourceSelectionRevision != nil }

    /// Exposed internally for deterministic testing of overlapping resource validations and removals.
    func applyResourceSelectionAsync(
        _ selectedURLs: [URL],
        validator: ((String, URL, [URL], UUID) -> Bool)? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        commitCurrentEditorText()
        guard activeModeIndex == 1, let doc = documentSlot, let originalURL = doc.originalURL else {
            status.stringValue = ErrorFeedback.text("Choose a document first to resolve its referenced resources.")
            completion?(false)
            return
        }
        resourceSelectionRevision &+= 1
        let capturedSelectionRev = resourceSelectionRevision
        validatingResourceSelectionRevision = capturedSelectionRev
        invalidatePendingZIP(clearStatusMessage: false)
        updateActionAvailability()
        let text = doc.text
        let incidentID = draft.incident.id
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let valid: Bool
            if let validator {
                valid = validator(text, originalURL, selectedURLs, incidentID)
            } else {
                valid = (try? FeedbackReproduction.prepare(source: text, mode: "document", diagnostics: "", incident: incidentID, originalURL: originalURL, resources: selectedURLs)) != nil
            }
            DispatchQueue.main.async {
                guard let self else {
                    completion?(false)
                    return
                }
                if self.validatingResourceSelectionRevision == capturedSelectionRev {
                    self.validatingResourceSelectionRevision = nil
                }
                guard !self.isClosed,
                      self.resourceSelectionRevision == capturedSelectionRev,
                      self.activeModeIndex == 1,
                      var currentDoc = self.documentSlot,
                      currentDoc.originalURL == originalURL else {
                    self.updateActionAvailability()
                    completion?(false)
                    return
                }
                if valid {
                    currentDoc.resources = selectedURLs
                    self.documentSlot = currentDoc
                    self.clearOperationFailure()
                    self.invalidatePendingZIP()
                    self.updateFiles()
                    self.updateActionAvailability()
                    completion?(true)
                } else {
                    self.status.stringValue = ErrorFeedback.text("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.")
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, reason: .invalidInput, stage: "material-validate"))
                    self.updateActionAvailability()
                    completion?(false)
                }
            }
        }
    }

    @objc private func chooseResources() {
        commitCurrentEditorText()
        guard activeModeIndex == 1, let doc = documentSlot, let originalURL = doc.originalURL else {
            status.stringValue = ErrorFeedback.text("Choose a document first to resolve its referenced resources.")
            return
        }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false; panel.directoryURL = originalURL.deletingLastPathComponent()
        guard panel.runModal() == .OK else { return }
        applyResourceSelectionAsync(panel.urls)
    }

    @objc func removeResources() {
        resourceSelectionRevision &+= 1
        validatingResourceSelectionRevision = nil
        if isChoosingDocument {
            isChoosingDocument = false
            clearBusyDocumentStatus()
        }
        if activeModeIndex == 1, var doc = documentSlot {
            doc.resources = []
            documentSlot = doc
        } else {
            sampleSlot.resources = []
        }
        invalidatePendingZIP()
        updateFiles()
        updateActionAvailability()
    }

    private func updateFiles() {
        let currentResources = activeSlot?.resources ?? []
        files.stringValue = ErrorFeedback.text("Selected resources:") + " " + (currentResources.isEmpty ? "0" : currentResources.map(\.lastPathComponent).joined(separator: ", "))
    }

    /// Runs frozen package preparation and ZIP compression off the main thread, guarded by revision,
    /// selection revision, closure, and atomic pre-commit arbitration so cancelled operations never
    /// overwrite an existing file and committed writes report accurately (H6-05, H10-48).
    func writePackageAsync(
        to url: URL,
        package: FeedbackReproduction.Package,
        expectedSelectionRevision: UInt64? = nil,
        completion: ((Result<URL, Error>) -> Void)? = nil
    ) {
        let targetSelectionRev = expectedSelectionRevision ?? resourceSelectionRevision
        guard !isChoosingDocument, !isValidatingResources, resourceSelectionRevision == targetSelectionRev else {
            completion?(.failure(CancellationError()))
            return
        }
        zipOperationRevision &+= 1
        let capturedOpRev = zipOperationRevision
        zipCommitArbiter?.tryCancelBeforeCommit()
        let arbiter = ZIPCommitArbiter()
        zipCommitArbiter = arbiter
        let compressor = compressorURL
        updateActionAvailability()
        status.stringValue = ErrorFeedback.text("Preparing ZIP…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try package.writeZIP(
                    to: url,
                    shouldCancel: { arbiter.isCancelled },
                    beforeCommit: { arbiter.tryBeginCommit() },
                    compressorURL: compressor
                )
                arbiter.markCommitted()
                return url
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.zipCommitArbiter === arbiter { self.zipCommitArbiter = nil }
                let stillCurrent = !self.isClosed
                    && !self.isChoosingDocument
                    && self.zipOperationRevision == capturedOpRev
                    && self.resourceSelectionRevision == targetSelectionRev
                if !stillCurrent {
                    // If the atomic replace already committed before cancellation arrived, report
                    // the committed write accurately instead of pretending nothing was written (H10-48).
                    if case .success(let savedURL) = result, arbiter.didCommit {
                        if !self.isClosed {
                            self.status.stringValue = ErrorFeedback.text("Previous ZIP write finished before cancellation. Save a new ZIP for your updated selection.")
                        }
                        self.updateActionAvailability()
                        completion?(.success(savedURL))
                    } else {
                        self.updateActionAvailability()
                        completion?(.failure(CancellationError()))
                    }
                    return
                }
                switch result {
                case .success(let savedURL):
                    self.packageURL = savedURL
                    self.packageSelectionRevision = targetSelectionRev
                    self.clearOperationFailure()
                    self.status.stringValue = ErrorFeedback.text("ZIP prepared locally. Attach it on GitHub; it has not been uploaded.")
                case .failure(is CancellationError):
                    break
                case .failure(let error):
                    self.status.stringValue = ErrorFeedback.text("Could not prepare the ZIP. Remove resources, use a smaller sample, or choose another save location. Your report is preserved.")
                    self.recordOperationFailure(ErrorFeedback.capture(.general, error: error, stage: "material-package"))
                }
                self.updateActionAvailability()
                completion?(result)
            }
        }
    }

    @objc private func saveZIP() {
        guard !isChoosingDocument, !isValidatingResources else { return }
        // Merge any parent general-report redactions or diagnostics opt-out BEFORE packaging (H10-02).
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        guard let slot = activeSlot else {
            status.stringValue = ErrorFeedback.text("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample.")
            return
        }
        let modeName = (activeModeIndex == 1 && slot.provenance != "user-edited-fallback-sample") ? "document" : "sample"
        let includeDiag = include.state == .on
        draft.includeDiagnostics = includeDiag
        let diagReport = includeDiag ? draft.report : ""
        let incidentID = draft.incident.id
        let capturedSelectionRev = resourceSelectionRevision
        zipOperationRevision &+= 1
        let capturedOpRev = zipOperationRevision
        zipCommitArbiter?.tryCancelBeforeCommit()
        let arbiter = ZIPCommitArbiter()
        zipCommitArbiter = arbiter
        updateActionAvailability()
        status.stringValue = ErrorFeedback.text("Preparing ZIP…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let prepared = Result {
                try FeedbackReproduction.prepare(
                    source: slot.text,
                    mode: modeName,
                    diagnostics: diagReport,
                    incident: incidentID,
                    originalURL: slot.originalURL,
                    resources: slot.resources,
                    provenance: slot.provenance + "-reviewable-editable-copy",
                    shouldCancel: { arbiter.isCancelled }
                )
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.zipCommitArbiter === arbiter { self.zipCommitArbiter = nil }
                guard !self.isClosed,
                      !self.isChoosingDocument,
                      self.zipOperationRevision == capturedOpRev,
                      self.resourceSelectionRevision == capturedSelectionRev else {
                    self.updateActionAvailability()
                    return
                }
                self.updateActionAvailability()
                switch prepared {
                case .failure(is CancellationError):
                    break
                case .failure(let error):
                    self.status.stringValue = ErrorFeedback.text("Could not prepare the ZIP. Remove resources, use a smaller sample, or choose another save location. Your report is preserved.")
                    self.recordOperationFailure(ErrorFeedback.capture(.general, error: error, stage: "material-package"))
                case .success(let package):
                    // Re-sync live parent edits before review so diagnostics removed during prepare are never saved (H10-02).
                    if self.syncFromLiveParent() {
                        self.status.stringValue = ErrorFeedback.text("Diagnostics updated in the report window. Review and click Save Reproduction ZIP… again.")
                        return
                    }
                    let summary = package.entries.map { "\($0.name) · \($0.data.count) bytes" }.joined(separator: "\n")
                    let alert = NSAlert(); alert.messageText = ErrorFeedback.text("Review Package Contents")
                    alert.informativeText = summary + "\n\n" + ErrorFeedback.text("References not included:") + " \(package.missing.count)\n" + package.missing.joined(separator: "\n")
                    alert.addButton(withTitle: ErrorFeedback.text("Save Reproduction ZIP…")); alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
                    guard alert.runModal() == .alertFirstButtonReturn,
                          !self.isClosed,
                          !self.isChoosingDocument,
                          self.zipOperationRevision == capturedOpRev,
                          self.resourceSelectionRevision == capturedSelectionRev,
                          !self.syncFromLiveParent() else {
                        self.status.stringValue = ""
                        return
                    }
                    let panel = NSSavePanel(); panel.nameFieldStringValue = "FluxMarkdown-reproduction.zip"; panel.allowedFileTypes = ["zip"]
                    guard panel.runModal() == .OK,
                          let url = panel.url,
                          !self.isClosed,
                          !self.isChoosingDocument,
                          self.zipOperationRevision == capturedOpRev,
                          self.resourceSelectionRevision == capturedSelectionRev,
                          !self.syncFromLiveParent() else {
                        self.status.stringValue = ""
                        return
                    }
                    self.writePackageAsync(to: url, package: package, expectedSelectionRevision: capturedSelectionRev)
                }
            }
        }
    }

    @objc private func showZIP() {
        guard !isChoosingDocument,
              !isValidatingResources,
              let url = packageURL,
              packageSelectionRevision == resourceSelectionRevision,
              FileManager.default.fileExists(atPath: url.path) else {
            status.stringValue = ErrorFeedback.text("Save a ZIP first, then attach it from Finder.")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc func openPage() {
        guard !isChoosingDocument, !isValidatingResources else { return }
        // Merge any parent general-report redactions or diagnostics opt-out BEFORE handing off (H10-02).
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        guard let slot = activeSlot else {
            status.stringValue = ErrorFeedback.text("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample.")
            return
        }
        let modeName = (activeModeIndex == 1 && slot.provenance != "user-edited-fallback-sample") ? "document" : "sample"
        let includeDiag = include.state == .on
        handoffRevision &+= 1
        // Build an explicit immutable revisioned handoff snapshot instead of mutating a shared
        // draft in place behind an already-open IncidentReportWindow.
        let handoff = IncidentDraft(draft.incident)
        handoff.restoreNotes(draft.notes)
        handoff.textEditRevision = draft.textEditRevision
        handoff.diagnosticsEditRevision = draft.diagnosticsEditRevision
        handoff.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice
        handoff.includeDiagnostics = includeDiag
        handoff.customDiagnostics = draft.customDiagnostics
        handoff.includeDocument = true
        handoff.attachmentResources = slot.resources
        handoff.restoredUpload = false
        handoff.shareAttachment = false
        handoff.materialRevision = handoffRevision
        handoff.explicitMaterialSelection = true
        handoff.materialContext = FeedbackMaterialContext(
            document: slot.text,
            sample: modeName == "sample" ? slot.text : sampleSlot.text,
            originalURL: slot.originalURL,
            provenance: slot.provenance,
            displayName: slot.displayName ?? (modeName == "sample" ? "sample.md" : "document.md"),
            mode: modeName
        )
        reportHandler(handoff)
    }

    func windowWillClose(_ notification: Notification) {
        preserveSlotsForIncident()
        isClosed = true
        isChoosingDocument = false
        clearBusyDocumentStatus()
        validatingResourceSelectionRevision = nil
        activeDocumentChooseToken &+= 1
        resourceSelectionRevision &+= 1
        invalidatePendingZIP()
    }
}
