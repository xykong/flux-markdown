import AppKit
import Combine

/// Optional content-sharing UI. Nothing is uploaded by package preparation.
final class FeedbackMaterialWindow: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    struct MaterialSlot: Equatable, Codable {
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

    private struct DestinationSupersededError: Error {}

    private struct PreservedMaterialState: Codable {
        var sampleSlot: MaterialSlot
        var documentSlot: MaterialSlot?
        var previousDocumentSlot: MaterialSlot?
        var activeModeIndex: Int
        var includeDiagnostics: Bool
        var diagnosticsEditRevision: UInt64
        var diagnosticsContentRevision: UInt64
        var explicitDiagnosticsChoice: Bool
        var customDiagnostics: String?
        var notes: String
        var textEditRevision: UInt64

        var approximateByteSize: Int {
            sampleSlot.text.utf8.count
                + (documentSlot?.text.utf8.count ?? 0)
                + (previousDocumentSlot?.text.utf8.count ?? 0)
                + (customDiagnostics?.utf8.count ?? 0)
                + notes.utf8.count
        }
    }

    private enum StatusMessageKind: Equatable {
        case none
        case preparingDocument
        case key(String, tone: FeedbackStatusBanner.Tone = .warning)
    }

    private enum SpillLoadOutcome {
        case absent
        case restored(PreservedMaterialState, fileURL: URL)
        case unreadable(Error, fileURL: URL)
    }

    private enum PendingCloseDisposition {
        case none
        case alreadyPreserved
        case discard
    }

    private enum ZIPVerificationOutcome {
        case valid
        case changed
        case readFailed(Error)
    }

    private static let maxPreservedEntryCount = 64
    static var maxPreservedByteBudgetForTesting: Int?
    static var maxSpillEntryBytesForTesting: Int?
    static var maxSpillTotalBytesForTesting: Int?
    static var zipInputLimitForTesting: Int?
    private static var maxPreservedByteBudget: Int { maxPreservedByteBudgetForTesting ?? (24 * 1024 * 1024) }
    private static var maxSpillEntryBytes: Int { maxSpillEntryBytesForTesting ?? (48 * 1024 * 1024) }
    private static var maxSpillTotalBytes: Int { maxSpillTotalBytesForTesting ?? (64 * 1024 * 1024) }
    private static var retained: [UUID: FeedbackMaterialWindow] = [:]
    private static var preservedStates: [UUID: PreservedMaterialState] = [:]
    private static var preservedOrder: [UUID] = []
    /// Optional test overrides for spill I/O, close-confirmation alert, and plain-text save (H12-13, H13-01, H13-11..H13-13).
    static var spillDirectoryForTesting: URL?
    static var spillFileReaderForTesting: ((URL) throws -> Data)?
    static var spillFileWriterForTesting: ((Data, URL) throws -> Void)?
    static var spillFileRemoverForTesting: ((URL) throws -> Void)?
    static var spillDirectoryEnumeratorForTesting: ((URL) throws -> [(url: URL, mtime: Date, size: Int)])?
    static var confirmOversizedCloseAlertForTesting: ((FeedbackMaterialWindow) -> OversizedCloseChoice)?
    static var confirmSpillRestoreConflictForTesting: ((FeedbackMaterialWindow) -> SpillRestoreConflictChoice)?
    static var lastOversizedCloseOfferedPlainTextForTesting = false
    static var lastOversizedCloseOfferedZIPForTesting = false
    enum OversizedCloseChoice { case keepOpen, saveZIP, savePlainText, discardAndClose }
    enum SpillRestoreConflictChoice { case keepBoth, useRestored, keepCurrent }

    private static var spillDirectory: URL {
        spillDirectoryForTesting
            ?? SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("FeedbackMaterialSpill", isDirectory: true)
    }

    private static func spillFileURL(for id: UUID) -> URL {
        spillDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    /// Distinct secondary spill filename used when `id`'s primary spill file is currently unreadable
    /// so closing with >24 MiB of new edits never destroys the protected original copy (H14-01).
    private static func secondarySpillFileURL(for id: UUID) -> URL {
        spillDirectory.appendingPathComponent("\(id.uuidString).new-draft.json")
    }

    private static func incidentIDFromSpillFilename(_ filename: String) -> UUID? {
        if filename.hasSuffix(".new-draft.json") {
            return UUID(uuidString: String(filename.dropLast(".new-draft.json".count)))
        }
        if filename.hasSuffix(".json") {
            return UUID(uuidString: String(filename.dropLast(".json".count)))
        }
        return nil
    }

    /// Transactionally encodes, validates budget, and writes `state` without EVER deleting another
    /// incident's sole saved draft. Only entries backed by live RAM or an open window are eligible
    /// for post-publication reclamation, and even those are reclaimed ONLY AFTER the new spill
    /// succeeds atomically (H13-13, H14-01, H14-02).
    private static func writeSpillState(_ state: PreservedMaterialState, for id: UUID, preserveProtectedPrimary: Bool = false) -> Bool {
        guard state.approximateByteSize <= maxSpillEntryBytes else { return false }
        let dir = spillDirectory
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(state)
            guard data.count <= maxSpillTotalBytes else { return false }

            let target = preserveProtectedPrimary ? secondarySpillFileURL(for: id) : spillFileURL(for: id)
            let targetName = target.lastPathComponent
            let entries: [(url: URL, mtime: Date, size: Int)]
            if let enumerator = spillDirectoryEnumeratorForTesting {
                entries = try enumerator(dir)
            } else {
                let files = try FileManager.default.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
                )
                var collected: [(url: URL, mtime: Date, size: Int)] = []
                for file in files where file.pathExtension == "json" {
                    let vals = try file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard vals.isRegularFile == true, vals.isSymbolicLink != true else { continue }
                    guard let sz = vals.fileSize, sz >= 0 else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    collected.append((file, vals.contentModificationDate ?? .distantPast, sz))
                }
                entries = collected
            }

            let otherEntries = entries.filter { $0.url.lastPathComponent != targetName }
            var soleCopyBytes = 0
            var disposableEntries: [(url: URL, mtime: Date, size: Int)] = []
            for entry in otherEntries {
                let entryID = incidentIDFromSpillFilename(entry.url.lastPathComponent)
                let isBackedInMemoryOrOpen = entryID.map { preservedStates[$0] != nil || retained[$0] != nil } ?? false
                let isOwnProtectedPrimary = preserveProtectedPrimary && entry.url.lastPathComponent == spillFileURL(for: id).lastPathComponent
                if isBackedInMemoryOrOpen && !isOwnProtectedPrimary {
                    disposableEntries.append(entry)
                } else {
                    soleCopyBytes += entry.size
                }
            }

            // Never delete another incident's sole saved draft (or our own protected unreadable file)
            // to make room; fail closed so the new window stays open and offers export (H14-02).
            guard soleCopyBytes + data.count <= maxSpillTotalBytes else {
                return false
            }

            let totalBeforeWrite = soleCopyBytes + disposableEntries.reduce(0) { $0 + $1.size } + data.count
            // Stage and publish replacement FIRST so a write error NEVER deletes any prior file (H14-02).
            if let writer = spillFileWriterForTesting {
                try writer(data, target)
            } else {
                try PrivateFileWriter.writeAtomic(data, to: target)
            }

            // Only AFTER successful atomic publication, reclaim disposable entries if over budget.
            if totalBeforeWrite > maxSpillTotalBytes {
                var remainingTotal = totalBeforeWrite
                let remover = spillFileRemoverForTesting ?? { try FileManager.default.removeItem(at: $0) }
                for entry in disposableEntries.sorted(by: { $0.mtime < $1.mtime }) {
                    guard remainingTotal > maxSpillTotalBytes else { break }
                    do {
                        try remover(entry.url)
                        remainingTotal -= entry.size
                    } catch {
                        continue
                    }
                }
                if remainingTotal > maxSpillTotalBytes {
                    // Could not reclaim disposable copies to honor the disk budget: roll back newly written file.
                    try? FileManager.default.removeItem(at: target)
                    return false
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// Loads an existing spill file WITHOUT deleting it up front so a transient read or decode
    /// failure never destroys the sole saved copy of oversized user edits (H13-01).
    private static func loadSpillState(at file: URL) -> SpillLoadOutcome {
        var st = stat()
        let exists = file.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        if !exists && errno == ENOENT {
            return .absent
        }
        do {
            let data: Data
            if let reader = spillFileReaderForTesting {
                data = try reader(file)
            } else {
                data = try BoundedFileReader.read(file, maxBytes: maxSpillTotalBytes, rejectSymlink: true)
            }
            let state = try JSONDecoder().decode(PreservedMaterialState.self, from: data)
            return .restored(state, fileURL: file)
        } catch {
            return .unreadable(error, fileURL: file)
        }
    }

    private static func loadSpillState(for id: UUID) -> SpillLoadOutcome {
        loadSpillState(at: spillFileURL(for: id))
    }

    static var totalPreservedInMemoryBytesForTesting: Int {
        preservedStates.values.reduce(0) { $0 + $1.approximateByteSize }
    }

    static var preservedInMemoryIncidentIDsForTesting: [UUID] {
        preservedOrder
    }

    static func clearPreservedStatesForTesting() {
        preservedStates.removeAll()
        preservedOrder.removeAll()
    }

    let draft: IncidentDraft
    /// Explicit material handoff stays on the review panel (`review: true`).
    var reportHandler: (IncidentDraft) -> Void = { ErrorFeedback.report($0, review: true) }
    /// One-action contextual route for material-handling failures (`review: false`, with fallback editor on launch failure, H11-19).
    var failureReportHandler: ((IncidentDraft, Bool) -> Void)?
    var compressorURL = URL(fileURLWithPath: "/usr/bin/ditto")
    /// Injectable provider for live parent general-draft synchronization (H10-02).
    var liveParentDraftProvider: ((UUID) -> IncidentDraft?)?
    /// Injectable ZIP writer hook for deterministic H11-02 destination-commit ordering tests.
    var zipWriterForTesting: ((FeedbackReproduction.Package, URL, @escaping () -> Bool, @escaping () -> Bool) throws -> Void)?
    /// Injectable ZIP writer hook returning the exact staged archive digest (H12-14).
    var zipWriterWithDigestForTesting: ((FeedbackReproduction.Package, URL, @escaping () -> Bool, @escaping () -> Bool) throws -> String)?
    /// Injectable Finder revealer hook for deterministic H11-02 Show ZIP verification tests.
    var fileRevealerForTesting: ((URL) -> Void)?
    /// Injectable destination & file writer hooks for plain-text Save As recovery (H13-12).
    var savePlainTextDestinationProviderForTesting: (() -> URL?)?
    var plainTextFileWriterForTesting: ((String, URL) throws -> Void)?
    /// Injectable hook observing detached confirmed ZIP save failures after window closure (H14-13).
    var detachedZIPSaveFailurePresenterForTesting: ((ErrorIncident, URL, Error, @escaping () -> Void) -> Void)?

    private let source = NSTextView()
    private let mode = NSPopUpButton()
    private let disclosureLabel = NSTextField(wrappingLabelWithString: "")
    private let chooseDocumentButton = NSButton(title: "", target: nil, action: nil)
    private let chooseResourcesButton = NSButton(title: "", target: nil, action: nil)
    private let removeResourcesButton = NSButton(title: "", target: nil, action: nil)
    private let instructionsLabel = NSTextField(wrappingLabelWithString: "")
    private let include = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
    private let saveButton = NSButton(title: ErrorFeedback.text("Save Reproduction ZIP…"), target: nil, action: nil)
    private let showZIPButton = NSButton(title: ErrorFeedback.text("Show ZIP in Finder"), target: nil, action: nil)
    private let openPageButton = NSButton(title: ErrorFeedback.text("Open Feedback Page"), target: nil, action: nil)
    private let restoreDocumentButton = NSButton(title: ErrorFeedback.text("Restore Previous Document"), target: nil, action: nil)
    private let retrySpillRestoreButton = NSButton(title: ErrorFeedback.text("Try Again"), target: nil, action: nil)
    private let failureControlsStack = NSStackView()
    private let failureDisclosureLabel = NSTextField(wrappingLabelWithString: "")
    private let includeFailureDiagnosticsCheckbox = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
    private let reportFailureButton = NSButton(title: ErrorFeedback.text("Report This Problem"), target: nil, action: nil)
    private let reviewFailureButton = NSButton(title: ErrorFeedback.text("Review Feedback…"), target: nil, action: nil)
    private let status = ObservedStatusLabel(wrappingLabelWithString: "")
    private var statusBanner: FeedbackStatusBanner?
    private let files = NSTextField(wrappingLabelWithString: "")
    private var currentStatusKind: StatusMessageKind = .none
    private var lastFailureIncident: ErrorIncident?
    private var lastFailureDraft: IncidentDraft?
    private var hasProtectedUnreadableSpill = false
    private var materialEditRevisionAtUnreadableLoad: UInt64 = 0
    private var pendingUnreadableSpillError: Error?
    private var pendingCloseDisposition: PendingCloseDisposition = .none
    private var operationFailureRevision: UInt64 = 0
    private var plainTextSaveAttemptID: UInt64 = 0
    private(set) var packageURL: URL?
    private var packageDigestSHA256: String?
    private var packageSelectionRevision: UInt64 = 0
    private var sampleSlot: MaterialSlot
    private var documentSlot: MaterialSlot?
    private var previousDocumentSlot: MaterialSlot?
    private var activeModeIndex = 0
    /// Cancellable pre-confirmation preparation arbiter (cancelled on close/edit); confirmed
    /// post-Save-Panel file writes run to completion independently via `DestinationPublicationQueue` (H14-13).
    private var prepareZIPArbiter: ZIPCommitArbiter?
    private var zipCommitArbiter: ZIPCommitArbiter?
    private var zipOperationRevision: UInt64 = 0
    private var resourceSelectionRevision: UInt64 = 0
    private var handoffRevision: UInt64 = 0
    private var languageCancellable: AnyCancellable?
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
    var documentTextForTesting: String? { documentSlot?.text }
    var editorTextForTesting: String { source.string }
    var includeDiagnosticsStateForTesting: Bool { include.state == .on }
    var statusTextForTesting: String { status.stringValue }
    var statusBannerToneForTesting: FeedbackStatusBanner.Tone? { statusBanner?.currentTone }
    var hasProtectedUnreadableSpillForTesting: Bool { hasProtectedUnreadableSpill }
    func clickRetrySpillRestoreForTesting() { retrySpillRestore() }
    func savePlainTextDraftForTesting(completion: ((Bool) -> Void)? = nil) { savePlainTextDraft(completion: completion) }
    var isSaveEnabledForTesting: Bool { saveButton.isEnabled }
    var isShowZIPEnabledForTesting: Bool { showZIPButton.isEnabled }
    var isOpenPageEnabledForTesting: Bool { openPageButton.isEnabled }
    var isChoosingDocumentForTesting: Bool { isChoosingDocument }
    var canRestorePreviousDocumentForTesting: Bool { !restoreDocumentButton.isHidden && previousDocumentSlot != nil }
    var isReportFailureVisibleForTesting: Bool { !failureControlsStack.isHidden && lastFailureIncident != nil }
    var lastFailureIncidentForTesting: ErrorIncident? { lastFailureIncident }
    var lastFailureDraftForTesting: IncidentDraft? { lastFailureDraft }
    var packageURLForTesting: URL? { packageURL }
    var resourceSelectionRevisionForTesting: UInt64 { resourceSelectionRevision }
    func setSourceTextForTesting(_ text: String) {
        source.string = text
        commitCurrentEditorText()
    }
    func recordOperationFailureForTesting(_ incident: ErrorIncident) {
        recordOperationFailure(incident)
    }
    static func registerRetainedForTesting(_ controller: FeedbackMaterialWindow) {
        retained[controller.draft.incident.id] = controller
    }
    func clickReportFailureForTesting() { reportLastFailure() }
    func clickReviewFailureForTesting() { reviewLastFailure() }
    func clickShowZIPForTesting() { showZIP() }
    func setFailureDiagnosticsIncludedForTesting(_ enabled: Bool) {
        includeFailureDiagnosticsCheckbox.state = enabled ? .on : .off
        toggleFailureDiagnostics()
    }
    static var retainedCountForTesting: Int { retained.count }
    static var preservedStateCountForTesting: Int { preservedStates.count }
    static var preservedTotalBytesForTesting: Int {
        preservedStates.values.reduce(0) { $0 + $1.approximateByteSize }
    }
    static func resetRetainedAndPreservedForTesting() {
        retained.removeAll()
        preservedStates.removeAll()
        preservedOrder.removeAll()
    }

    private func setStatus(_ kind: StatusMessageKind) {
        currentStatusKind = kind
        switch kind {
        case .none:
            status.stringValue = ""
        case .preparingDocument:
            status.stringValue = ErrorFeedback.text("Preparing current document…")
        case .key(let key, _):
            status.stringValue = ErrorFeedback.text(key)
        }
        syncStatusBannerTone()
    }

    private func syncStatusBannerTone() {
        guard let banner = statusBanner else { return }
        banner.isHidden = status.stringValue.isEmpty && failureControlsStack.isHidden
        guard !banner.isHidden else { return }
        if !failureControlsStack.isHidden {
            banner.applyTone(.error)
            return
        }
        switch currentStatusKind {
        case .none:
            banner.applyTone(.info)
        case .preparingDocument:
            banner.applyTone(.info)
        case .key(_, let tone):
            banner.applyTone(tone)
        }
    }

    /// Re-applies localized titles, controls, accessibility labels, status text, and layout direction
    /// when the app's UI language changes (H11-37).
    func applyLocalization() {
        window?.title = ErrorFeedback.text("Attach Reproduction Materials…")
        let lang = ErrorFeedback.preferenceProvider().uiLanguage
        window?.contentView?.userInterfaceLayoutDirection = InterfaceLayoutDirection.appKit(for: lang)
        disclosureLabel.stringValue = ErrorFeedback.text("Choose a sample or the complete document. Contents and selected resources may be public on GitHub. Review them before attaching. Creating a ZIP does not upload it.")
        let selectedMode = mode.indexOfSelectedItem
        mode.removeAllItems()
        mode.addItems(withTitles: [ErrorFeedback.text("Failed fragment"), ErrorFeedback.text("Complete document")])
        mode.selectItem(at: max(0, min(selectedMode, 1)))
        chooseDocumentButton.title = ErrorFeedback.text("Choose Document…")
        restoreDocumentButton.title = ErrorFeedback.text("Restore Previous Document")
        retrySpillRestoreButton.title = ErrorFeedback.text("Try Again")
        source.setAccessibilityLabel(ErrorFeedback.text("Reproduction content"))
        include.title = ErrorFeedback.text("Include diagnostics")
        chooseResourcesButton.title = ErrorFeedback.text("Choose Referenced Resources…")
        removeResourcesButton.title = ErrorFeedback.text("Remove Resources")
        failureDisclosureLabel.stringValue = ErrorFeedback.disclosure
        includeFailureDiagnosticsCheckbox.title = ErrorFeedback.text("Include diagnostics")
        reportFailureButton.title = ErrorFeedback.text("Report This Problem")
        reviewFailureButton.title = ErrorFeedback.text("Review Feedback…")
        saveButton.title = ErrorFeedback.text("Save Reproduction ZIP…")
        showZIPButton.title = ErrorFeedback.text("Show ZIP in Finder")
        openPageButton.title = ErrorFeedback.text("Open Feedback Page")
        instructionsLabel.stringValue = ErrorFeedback.text("Click Open Feedback Page to review your document in the feedback dialog, then upload it to FluxMarkdown’s attachment service before continuing to GitHub.")
        updateFiles()
        setStatus(currentStatusKind)
    }

    /// Synchronizes an already-open materials window immediately when its parent general report edits
    /// notes, redacts diagnostics, or toggles diagnostics off (H10-02).
    static func syncLiveParentDraftIfOpen(_ snapshot: IncidentDraft) {
        retained[snapshot.incident.id]?.sync(from: snapshot)
    }

    private func currentPreservedStateSnapshot() -> PreservedMaterialState {
        commitCurrentEditorText()
        return PreservedMaterialState(
            sampleSlot: sampleSlot,
            documentSlot: documentSlot,
            previousDocumentSlot: previousDocumentSlot,
            activeModeIndex: activeModeIndex,
            includeDiagnostics: draft.includeDiagnostics,
            diagnosticsEditRevision: draft.diagnosticsEditRevision,
            diagnosticsContentRevision: draft.diagnosticsContentRevision,
            explicitDiagnosticsChoice: draft.explicitDiagnosticsChoice,
            customDiagnostics: draft.customDiagnostics,
            notes: draft.notes,
            textEditRevision: draft.textEditRevision
        )
    }

    /// Enforces the 24 MiB in-memory archive ceiling BEFORE inserting so a single oversized closed
    /// window (>24 MiB) never exceeds the byte budget OR evicts earlier recoverable drafts (H12-13).
    /// Oversized states spill to bounded private 0600 disk storage and restore transparently on reopen.
    @discardableResult
    private func preserveSlotsForIncident() -> Bool {
        let id = draft.incident.id
        let state = currentPreservedStateSnapshot()
        let incomingBytes = state.approximateByteSize
        if incomingBytes > Self.maxPreservedByteBudget {
            // Never insert an oversized state into static RAM or evict earlier drafts.
            // If an unreadable primary spill file is protected, write new edits to the distinct
            // secondary spill filename so the unreadable original is NEVER overwritten (H14-01).
            Self.preservedStates.removeValue(forKey: id)
            Self.preservedOrder.removeAll { $0 == id }
            let wrote = Self.writeSpillState(state, for: id, preserveProtectedPrimary: hasProtectedUnreadableSpill)
            if wrote && !hasProtectedUnreadableSpill {
                try? FileManager.default.removeItem(at: Self.secondarySpillFileURL(for: id))
            }
            return wrote
        }
        // Protect an unreadable spill file on disk from silent cleanup when closing a smaller
        // fallback editor until explicit discard or a verified replacement/restore succeeds (H13-01, H14-01).
        if !hasProtectedUnreadableSpill {
            try? FileManager.default.removeItem(at: Self.spillFileURL(for: id))
            try? FileManager.default.removeItem(at: Self.secondarySpillFileURL(for: id))
        }
        // Evict oldest entries BEFORE inserting so aggregate in-memory bytes strictly stay <= 24 MiB.
        Self.preservedStates.removeValue(forKey: id)
        Self.preservedOrder.removeAll { $0 == id }
        var existingBytes = Self.preservedStates.values.reduce(0) { $0 + $1.approximateByteSize }
        while !Self.preservedOrder.isEmpty && (Self.preservedOrder.count >= Self.maxPreservedEntryCount || existingBytes + incomingBytes > Self.maxPreservedByteBudget) {
            let evicted = Self.preservedOrder.removeFirst()
            if let removed = Self.preservedStates.removeValue(forKey: evicted) {
                existingBytes -= removed.approximateByteSize
            }
        }
        Self.preservedStates[id] = state
        Self.preservedOrder.append(id)
        return true
    }

    static func show(_ draft: IncidentDraft) {
        let shouldPresent = !FeedbackPanelStyle.isRunningUnderXCTest
        if let existing = retained[draft.incident.id] {
            existing.isClosed = false
            existing.applyLocalization()
            existing.sync(from: draft)
            if shouldPresent {
                existing.showWindow(nil)
                NSApp.activate(ignoringOtherApps: true)
                existing.window?.makeKeyAndOrderFront(nil)
            }
            return
        }
        // Prune all already-closed controllers before inserting a new one (H11-20).
        let closedKeys = retained.compactMap { (key, controller) -> UUID? in
            (controller.isClosed && controller.window?.isVisible != true && controller.window?.isMiniaturized != true) ? key : nil
        }
        for key in closedKeys {
            retained[key]?.preserveSlotsForIncident()
            retained.removeValue(forKey: key)
        }
        let controller = FeedbackMaterialWindow(draft)
        retained[draft.incident.id] = controller
        if shouldPresent {
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.makeKeyAndOrderFront(nil)
        }
    }

    init(_ draft: IncidentDraft) {
        self.draft = draft
        self.handoffRevision = draft.materialRevision
        var restoredSpillFileToConsume: URL? = nil
        var restoredSecondarySpillFileToConsume: URL? = nil
        var restoredState: PreservedMaterialState? = Self.preservedStates[draft.incident.id]
        var hadSecondaryDraftWithProtectedPrimary = false
        if restoredState == nil {
            switch Self.loadSpillState(for: draft.incident.id) {
            case .absent:
                if case .restored(let secState, let secFile) = Self.loadSpillState(at: Self.secondarySpillFileURL(for: draft.incident.id)) {
                    restoredState = secState
                    restoredSecondarySpillFileToConsume = secFile
                }
            case .restored(let state, let fileURL):
                restoredState = state
                restoredSpillFileToConsume = fileURL
            case .unreadable(let error, _):
                self.hasProtectedUnreadableSpill = true
                self.pendingUnreadableSpillError = error
                // If user closed with >24 MiB of new edits while primary was unreadable, load the
                // distinct secondary draft while keeping the primary protected for reconciliation (H14-01).
                if case .restored(let secState, let secFile) = Self.loadSpillState(at: Self.secondarySpillFileURL(for: draft.incident.id)) {
                    restoredState = secState
                    restoredSecondarySpillFileToConsume = secFile
                    hadSecondaryDraftWithProtectedPrimary = true
                }
            }
        }
        if let preserved = restoredState {
            self.sampleSlot = preserved.sampleSlot
            self.documentSlot = preserved.documentSlot
            self.previousDocumentSlot = preserved.previousDocumentSlot
            self.activeModeIndex = preserved.activeModeIndex
            if preserved.diagnosticsEditRevision > draft.diagnosticsEditRevision {
                draft.includeDiagnostics = preserved.includeDiagnostics
                draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
                draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
            }
            if preserved.diagnosticsContentRevision > draft.diagnosticsContentRevision {
                draft.customDiagnostics = preserved.customDiagnostics
                draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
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
        window.contentView = FeedbackCanvasView(frame: NSRect(origin: .zero, size: geometry.initialSize))

        // MARK: Pinned Header
        let headerSurface = FeedbackSurfaceCard(variant: .headerWash, cornerRadius: 0)
        headerSurface.translatesAutoresizingMaskIntoConstraints = false
        let iconBadge = FeedbackIconBadge(symbolName: "doc.zipper", fallbacks: ["doc.text.fill", "paperclip"], tint: .controlAccentColor, size: 36)
        disclosureLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        disclosureLabel.textColor = .secondaryLabelColor
        disclosureLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let headerRow = NSStackView(views: [iconBadge, disclosureLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 12
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerSurface.addSubview(headerRow)
        let headerSeparator = FeedbackPanelStyle.makeHairlineSeparator()

        let outerScroll = NSScrollView()
        outerScroll.hasVerticalScroller = true
        outerScroll.hasHorizontalScroller = false
        outerScroll.autohidesScrollers = true
        outerScroll.scrollerStyle = .overlay
        outerScroll.drawsBackground = false
        outerScroll.borderType = .noBorder
        outerScroll.translatesAutoresizingMaskIntoConstraints = false

        let documentContainer = FlippedDocumentView()
        documentContainer.translatesAutoresizingMaskIntoConstraints = false
        outerScroll.documentView = documentContainer

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = FeedbackPanelStyle.sectionSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Card 1: Material Mode & Editor
        let editorCard = FeedbackSurfaceCard(variant: .card)
        editorCard.translatesAutoresizingMaskIntoConstraints = false
        let editorStack = NSStackView()
        editorStack.orientation = .vertical
        editorStack.alignment = .leading
        editorStack.spacing = 10
        editorStack.translatesAutoresizingMaskIntoConstraints = false

        mode.addItems(withTitles: [ErrorFeedback.text("Failed fragment"), ErrorFeedback.text("Complete document")])
        mode.target = self; mode.action = #selector(changeMaterialMode)
        mode.selectItem(at: activeModeIndex)
        FeedbackPanelStyle.styleSecondaryButton(chooseDocumentButton, symbolName: "doc.badge.plus", fallbacks: ["folder"])
        chooseDocumentButton.target = self; chooseDocumentButton.action = #selector(chooseDocument)
        FeedbackPanelStyle.styleSecondaryButton(restoreDocumentButton, symbolName: "arrow.uturn.backward")
        restoreDocumentButton.target = self; restoreDocumentButton.action = #selector(restorePreviousDocument)
        restoreDocumentButton.isHidden = true
        let modeSpacer = NSView()
        modeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let toolbarRow = NSStackView(views: [mode, modeSpacer, restoreDocumentButton, chooseDocumentButton])
        toolbarRow.orientation = .horizontal
        toolbarRow.alignment = .centerY
        toolbarRow.spacing = 8
        toolbarRow.translatesAutoresizingMaskIntoConstraints = false
        editorStack.addArrangedSubview(toolbarRow)

        let editorBox = FeedbackTextEditorBox(
            textView: source,
            minHeight: 160,
            preferredHeight: 230,
            font: .monospacedSystemFont(ofSize: 12, weight: .regular),
            lineSpacing: 2.5,
            editable: true
        )
        source.delegate = self
        source.string = activeSlot?.text ?? ""
        editorStack.addArrangedSubview(editorBox)
        editorCard.addSubview(editorStack)
        stack.addArrangedSubview(editorCard)

        // Card 2: Resources & Diagnostics Options
        let optionsCard = FeedbackSurfaceCard(variant: .card)
        optionsCard.translatesAutoresizingMaskIntoConstraints = false
        let optionsStack = NSStackView()
        optionsStack.orientation = .vertical
        optionsStack.alignment = .leading
        optionsStack.spacing = 10
        optionsStack.translatesAutoresizingMaskIntoConstraints = false

        include.font = .systemFont(ofSize: 12.5, weight: .medium)
        include.target = self; include.action = #selector(toggleIncludeDiagnostics)
        include.state = draft.includeDiagnostics ? .on : .off
        optionsStack.addArrangedSubview(include)
        let optionsDivider = FeedbackPanelStyle.makeHairlineSeparator()
        optionsStack.addArrangedSubview(optionsDivider)

        FeedbackPanelStyle.styleSecondaryButton(chooseResourcesButton, symbolName: "photo.on.rectangle.angled", fallbacks: ["paperclip"])
        chooseResourcesButton.target = self; chooseResourcesButton.action = #selector(chooseResources)
        FeedbackPanelStyle.styleSecondaryButton(removeResourcesButton, symbolName: "trash", destructive: true)
        removeResourcesButton.target = self; removeResourcesButton.action = #selector(removeResources)
        let resourceActions = NSStackView(views: [chooseResourcesButton, removeResourcesButton])
        resourceActions.orientation = .horizontal
        resourceActions.alignment = .centerY
        resourceActions.spacing = 8
        optionsStack.addArrangedSubview(resourceActions)

        files.font = .systemFont(ofSize: 11.5, weight: .regular)
        files.textColor = .secondaryLabelColor
        files.isSelectable = true
        optionsStack.addArrangedSubview(files)

        instructionsLabel.font = .systemFont(ofSize: 11, weight: .regular)
        instructionsLabel.textColor = .secondaryLabelColor
        optionsStack.addArrangedSubview(instructionsLabel)
        optionsCard.addSubview(optionsStack)
        stack.addArrangedSubview(optionsCard)

        // Semantic Status Banner + Embedded Material Failure Controls
        failureControlsStack.orientation = .vertical
        failureControlsStack.alignment = .leading
        failureControlsStack.spacing = 8
        failureDisclosureLabel.font = .systemFont(ofSize: 11, weight: .regular)
        failureDisclosureLabel.textColor = .secondaryLabelColor
        includeFailureDiagnosticsCheckbox.target = self
        includeFailureDiagnosticsCheckbox.action = #selector(toggleFailureDiagnostics)
        includeFailureDiagnosticsCheckbox.state = .on
        FeedbackPanelStyle.styleSecondaryButton(retrySpillRestoreButton, symbolName: "arrow.clockwise")
        retrySpillRestoreButton.target = self
        retrySpillRestoreButton.action = #selector(retrySpillRestore)
        retrySpillRestoreButton.isHidden = !hasProtectedUnreadableSpill
        FeedbackPanelStyle.styleSecondaryButton(reportFailureButton, symbolName: "exclamationmark.bubble", fallbacks: ["exclamationmark.triangle"])
        reportFailureButton.target = self
        reportFailureButton.action = #selector(reportLastFailure)
        FeedbackPanelStyle.styleSecondaryButton(reviewFailureButton, symbolName: "doc.text.magnifyingglass", fallbacks: ["eye"])
        reviewFailureButton.target = self
        reviewFailureButton.action = #selector(reviewLastFailure)
        let failureButtonsRow = NSStackView(views: [retrySpillRestoreButton, reportFailureButton, reviewFailureButton])
        failureButtonsRow.spacing = 8
        failureControlsStack.addArrangedSubview(failureDisclosureLabel)
        failureControlsStack.addArrangedSubview(includeFailureDiagnosticsCheckbox)
        failureControlsStack.addArrangedSubview(failureButtonsRow)
        failureControlsStack.isHidden = true

        let banner = FeedbackStatusBanner(statusLabel: status, actionsView: failureControlsStack)
        banner.isHidden = true
        statusBanner = banner
        stack.addArrangedSubview(banner)

        status.onStringValueChanged = { [weak self] _ in
            self?.syncStatusBannerTone()
        }

        // MARK: Pinned Footer Action Bar
        let footerSeparator = FeedbackPanelStyle.makeHairlineSeparator()
        let footerSurface = FeedbackSurfaceCard(variant: .footerBar, cornerRadius: 0)
        footerSurface.translatesAutoresizingMaskIntoConstraints = false
        FeedbackPanelStyle.styleSecondaryButton(saveButton, symbolName: "square.and.arrow.down", fallbacks: ["arrow.down.doc"])
        saveButton.target = self; saveButton.action = #selector(saveZIP)
        FeedbackPanelStyle.styleSecondaryButton(showZIPButton, symbolName: "folder")
        showZIPButton.target = self; showZIPButton.action = #selector(showZIP)
        FeedbackPanelStyle.stylePrimaryButton(openPageButton)
        openPageButton.target = self; openPageButton.action = #selector(openPage)
        openPageButton.keyEquivalent = "\r"
        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footerActions = NSStackView(views: [saveButton, showZIPButton, footerSpacer, openPageButton])
        footerActions.orientation = .horizontal
        footerActions.alignment = .centerY
        footerActions.spacing = 10
        footerActions.translatesAutoresizingMaskIntoConstraints = false
        footerSurface.addSubview(footerActions)

        documentContainer.addSubview(stack)
        let rootView = window.contentView!
        rootView.addSubview(outerScroll)
        rootView.addSubview(headerSurface)
        rootView.addSubview(headerSeparator)
        rootView.addSubview(footerSeparator)
        rootView.addSubview(footerSurface)

        let pad = FeedbackPanelStyle.windowHorizontalPadding
        NSLayoutConstraint.activate([
            headerSurface.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            headerSurface.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            headerSurface.topAnchor.constraint(equalTo: rootView.topAnchor),
            headerRow.leadingAnchor.constraint(equalTo: headerSurface.leadingAnchor, constant: pad),
            headerRow.trailingAnchor.constraint(equalTo: headerSurface.trailingAnchor, constant: -pad),
            headerRow.topAnchor.constraint(equalTo: headerSurface.topAnchor, constant: 14),
            headerRow.bottomAnchor.constraint(equalTo: headerSurface.bottomAnchor, constant: -14),

            headerSeparator.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            headerSeparator.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            headerSeparator.topAnchor.constraint(equalTo: headerSurface.bottomAnchor),

            outerScroll.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            outerScroll.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            outerScroll.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor),
            outerScroll.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor),
            documentContainer.widthAnchor.constraint(equalTo: outerScroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: documentContainer.leadingAnchor, constant: pad),
            stack.trailingAnchor.constraint(equalTo: documentContainer.trailingAnchor, constant: -pad),
            stack.topAnchor.constraint(equalTo: documentContainer.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: documentContainer.bottomAnchor, constant: -16),

            editorCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            editorStack.leadingAnchor.constraint(equalTo: editorCard.leadingAnchor, constant: 14),
            editorStack.trailingAnchor.constraint(equalTo: editorCard.trailingAnchor, constant: -14),
            editorStack.topAnchor.constraint(equalTo: editorCard.topAnchor, constant: 12),
            editorStack.bottomAnchor.constraint(equalTo: editorCard.bottomAnchor, constant: -12),
            toolbarRow.widthAnchor.constraint(equalTo: editorStack.widthAnchor),
            editorBox.widthAnchor.constraint(equalTo: editorStack.widthAnchor),

            optionsCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            optionsStack.leadingAnchor.constraint(equalTo: optionsCard.leadingAnchor, constant: 14),
            optionsStack.trailingAnchor.constraint(equalTo: optionsCard.trailingAnchor, constant: -14),
            optionsStack.topAnchor.constraint(equalTo: optionsCard.topAnchor, constant: 12),
            optionsStack.bottomAnchor.constraint(equalTo: optionsCard.bottomAnchor, constant: -12),
            optionsDivider.widthAnchor.constraint(equalTo: optionsStack.widthAnchor),
            files.widthAnchor.constraint(equalTo: optionsStack.widthAnchor),
            instructionsLabel.widthAnchor.constraint(equalTo: optionsStack.widthAnchor),

            banner.widthAnchor.constraint(equalTo: stack.widthAnchor),
            failureDisclosureLabel.widthAnchor.constraint(equalTo: failureControlsStack.widthAnchor),

            footerSeparator.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            footerSeparator.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            footerSeparator.bottomAnchor.constraint(equalTo: footerSurface.topAnchor),

            footerSurface.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            footerSurface.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            footerSurface.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            footerActions.leadingAnchor.constraint(equalTo: footerSurface.leadingAnchor, constant: pad),
            footerActions.trailingAnchor.constraint(equalTo: footerSurface.trailingAnchor, constant: -pad),
            footerActions.topAnchor.constraint(equalTo: footerSurface.topAnchor, constant: 12),
            footerActions.bottomAnchor.constraint(equalTo: footerSurface.bottomAnchor, constant: -14),
        ])
        applyLocalization()
        languageCancellable = AppearancePreference.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyLocalization()
            }
        updateActionAvailability(); updateFiles(); window.center()
        // Consume the restored spill file ONLY AFTER the editor has adopted its slots, and surface
        // retry + contextual feedback whenever an existing spill file could not be read (H13-01).
        if let spillFile = restoredSpillFileToConsume {
            try? FileManager.default.removeItem(at: spillFile)
        }
        if let secFile = restoredSecondarySpillFileToConsume {
            try? FileManager.default.removeItem(at: secFile)
        }
        if hasProtectedUnreadableSpill {
            // If new edits were restored from secondary spill, advance resourceSelectionRevision
            // beyond materialEditRevisionAtUnreadableLoad so Retry recognizes both drafts exist (H14-01).
            materialEditRevisionAtUnreadableLoad = resourceSelectionRevision
            if hadSecondaryDraftWithProtectedPrimary {
                resourceSelectionRevision &+= 1
            }
            let err = pendingUnreadableSpillError
            pendingUnreadableSpillError = nil
            setStatus(.key("Could not restore previously saved oversized edits. Retry restoring them or discard them to start fresh.", tone: .error))
            recordOperationFailure(ErrorFeedback.capture(.fileRead, error: err, stage: "material-spill-restore"))
            retrySpillRestoreButton.isHidden = false
        }
    }
    required init?(coder: NSCoder) { nil }

    @objc private func retrySpillRestore() {
        commitCurrentEditorText()
        switch Self.loadSpillState(for: draft.incident.id) {
        case .absent:
            hasProtectedUnreadableSpill = false
            retrySpillRestoreButton.isHidden = true
            clearOperationFailure()
            setStatus(.none)
        case .restored(let preserved, let fileURL):
            let currentHasNewEdits = resourceSelectionRevision > materialEditRevisionAtUnreadableLoad
            var choice: SpillRestoreConflictChoice = .useRestored
            if currentHasNewEdits {
                if let hook = Self.confirmSpillRestoreConflictForTesting {
                    choice = hook(self)
                } else if FeedbackPanelStyle.isRunningUnderXCTest {
                    choice = .keepBoth
                } else {
                    let alert = NSAlert()
                    alert.alertStyle = .informational
                    alert.messageText = ErrorFeedback.text("Restore previously saved edits?")
                    alert.informativeText = ErrorFeedback.text("You edited the current draft while the earlier oversized copy was unreadable. Keep both versions, replace with the restored copy, or keep your current edits.")
                    alert.addButton(withTitle: ErrorFeedback.text("Keep Both"))
                    alert.addButton(withTitle: ErrorFeedback.text("Use Restored Copy"))
                    alert.addButton(withTitle: ErrorFeedback.text("Keep Current Edits"))
                    switch alert.runModal() {
                    case .alertSecondButtonReturn: choice = .useRestored
                    case .alertThirdButtonReturn: choice = .keepCurrent
                    default: choice = .keepBoth
                    }
                }
            }

            if choice == .keepCurrent {
                // Keep the current editor edits intact; leave the recovered file untouched until explicit discard.
                setStatus(.key("Kept your current edits. Previously saved copy remains on disk until discarded."))
                return
            }

            if choice == .keepBoth {
                // Non-destructively preserve BOTH the newly edited text AND the restored copy across slots (H14-01).
                let currentText = activeSlot?.text ?? source.string
                let currentSlotCopy = activeSlot ?? MaterialSlot(
                    text: currentText,
                    originalURL: nil,
                    provenance: "user-edited-sample",
                    displayName: "sample.md",
                    resources: []
                )
                let restoredPrimary = (preserved.activeModeIndex == 1 ? preserved.documentSlot : nil) ?? preserved.sampleSlot
                if activeModeIndex == 1 {
                    // Current edits live in documentSlot; keep restored copy in sampleSlot & previousDocumentSlot.
                    if sampleSlot.text.isEmpty {
                        sampleSlot = MaterialSlot(
                            text: restoredPrimary.text,
                            originalURL: restoredPrimary.originalURL,
                            provenance: restoredPrimary.provenance,
                            displayName: restoredPrimary.displayName ?? "restored-sample.md",
                            resources: restoredPrimary.resources
                        )
                    } else {
                        previousDocumentSlot = restoredPrimary
                    }
                } else {
                    // Current edits live in sampleSlot; place restored copy in documentSlot (or previousDocumentSlot if occupied).
                    if documentSlot == nil {
                        documentSlot = restoredPrimary
                    } else {
                        previousDocumentSlot = documentSlot
                        documentSlot = restoredPrimary
                    }
                    sampleSlot = currentSlotCopy
                }
                if preserved.diagnosticsEditRevision > draft.diagnosticsEditRevision {
                    draft.includeDiagnostics = preserved.includeDiagnostics
                    draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
                    draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
                }
                if preserved.diagnosticsContentRevision > draft.diagnosticsContentRevision {
                    draft.customDiagnostics = preserved.customDiagnostics
                    draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
                }
                if preserved.textEditRevision > draft.textEditRevision {
                    draft.notes = preserved.notes
                    draft.textEditRevision = preserved.textEditRevision
                }
                hasProtectedUnreadableSpill = false
                retrySpillRestoreButton.isHidden = true
                try? FileManager.default.removeItem(at: fileURL)
                try? FileManager.default.removeItem(at: Self.secondarySpillFileURL(for: draft.incident.id))
                clearOperationFailure()
                resourceSelectionRevision &+= 1
                invalidatePendingZIP(clearStatusMessage: false)
                updateFiles()
                updateActionAvailability()
                setStatus(.key("Kept both versions. Switch material mode or use Restore Previous Document to access both drafts.", tone: .success))
                return
            }

            sampleSlot = preserved.sampleSlot
            documentSlot = preserved.documentSlot
            previousDocumentSlot = preserved.previousDocumentSlot
            activeModeIndex = preserved.activeModeIndex
            if preserved.diagnosticsEditRevision > draft.diagnosticsEditRevision {
                draft.includeDiagnostics = preserved.includeDiagnostics
                draft.diagnosticsEditRevision = preserved.diagnosticsEditRevision
                draft.explicitDiagnosticsChoice = preserved.explicitDiagnosticsChoice
            }
            if preserved.diagnosticsContentRevision > draft.diagnosticsContentRevision {
                draft.customDiagnostics = preserved.customDiagnostics
                draft.diagnosticsContentRevision = preserved.diagnosticsContentRevision
            }
            if preserved.textEditRevision > draft.textEditRevision {
                draft.notes = preserved.notes
                draft.textEditRevision = preserved.textEditRevision
            }
            mode.selectItem(at: activeModeIndex)
            include.state = draft.includeDiagnostics ? .on : .off
            source.string = activeSlot?.text ?? ""
            hasProtectedUnreadableSpill = false
            retrySpillRestoreButton.isHidden = true
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: Self.secondarySpillFileURL(for: draft.incident.id))
            clearOperationFailure()
            resourceSelectionRevision &+= 1
            invalidatePendingZIP(clearStatusMessage: false)
            updateFiles()
            updateActionAvailability()
            setStatus(.key("Restored previous draft notes.", tone: .success))
        case .unreadable(let error, _):
            hasProtectedUnreadableSpill = true
            retrySpillRestoreButton.isHidden = false
            setStatus(.key("Could not restore previously saved oversized edits. Retry restoring them or discard them to start fresh.", tone: .error))
            recordOperationFailure(ErrorFeedback.capture(.fileRead, error: error, stage: "material-spill-restore"))
        }
    }

    private func recordOperationFailure(_ incident: ErrorIncident) {
        operationFailureRevision &+= 1
        lastFailureIncident = incident
        let failureDraft = IncidentDraft(incident)
        // Never include the selected material automatically when reporting a material-handling error (H10-49).
        failureDraft.includeDocument = false
        failureDraft.materialContext = nil
        failureDraft.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
        lastFailureDraft = failureDraft
        failureControlsStack.isHidden = false
        statusBanner?.isHidden = false
        statusBanner?.applyTone(.error)
    }

    private func clearOperationFailure() {
        lastFailureIncident = nil
        lastFailureDraft = nil
        failureControlsStack.isHidden = true
        retrySpillRestoreButton.isHidden = !hasProtectedUnreadableSpill
        syncStatusBannerTone()
    }

    @objc private func toggleFailureDiagnostics() {
        lastFailureDraft?.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
    }

    @objc private func reportLastFailure() {
        guard let failureDraft = lastFailureDraft else { return }
        failureDraft.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
        if let handler = failureReportHandler {
            handler(failureDraft, false)
            return
        }
        // One-action contextual route without compulsory local editor, falling back on browser launch failure (H11-19).
        ErrorFeedback.report(failureDraft, review: false, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    @objc private func reviewLastFailure() {
        guard let failureDraft = lastFailureDraft else { return }
        failureDraft.includeDiagnostics = (includeFailureDiagnosticsCheckbox.state == .on)
        if let handler = failureReportHandler {
            handler(failureDraft, true)
            return
        }
        ErrorFeedback.report(failureDraft, review: true, failure: { failedDraft in
            ErrorFeedback.showDraft(failedDraft, failed: true)
        })
    }

    private func invalidatePendingZIP(clearStatusMessage: Bool = true, cancelConfirmedWrite: Bool = true) {
        let hadActiveOrPreparedZIP = (prepareZIPArbiter != nil) || (zipCommitArbiter != nil) || (packageURL != nil)
        zipOperationRevision &+= 1
        if let prep = prepareZIPArbiter {
            prep.tryCancelBeforeCommit()
            prepareZIPArbiter = nil
        }
        if cancelConfirmedWrite, let arbiter = zipCommitArbiter {
            if arbiter.tryCancelBeforeCommit() {
                zipCommitArbiter = nil
            }
            // If `arbiter` is already `.committing`, keep it owned until its rename finishes (H11-02);
            // DestinationPublicationQueue orders any subsequent Save right behind it cleanly.
        }
        packageURL = nil
        packageDigestSHA256 = nil
        packageSelectionRevision = 0
        updateActionAvailability()
        if clearStatusMessage && hadActiveOrPreparedZIP {
            setStatus(.key("Selection changed. Save a new ZIP before attaching it on GitHub."))
        }
    }

    private func updateActionAvailability() {
        let busy = isChoosingDocument || isValidatingResources
        let hasSelection = activeSlot != nil && !busy
        saveButton.isEnabled = hasSelection && prepareZIPArbiter == nil && zipCommitArbiter == nil
        openPageButton.isEnabled = hasSelection
        showZIPButton.isEnabled = !busy && packageURL != nil && packageDigestSHA256 != nil && packageSelectionRevision == resourceSelectionRevision
        // Keep Restore Previous Document available whenever a prior edited document is saved,
        // including across mode switches and cancelled pickers (H09).
        restoreDocumentButton.isHidden = (previousDocumentSlot == nil) || isChoosingDocument
    }

    private func clearBusyDocumentStatus(forToken token: UInt64? = nil) {
        guard let activeToken = busyDocumentStatusToken else { return }
        if let token, activeToken != token { return }
        busyDocumentStatusToken = nil
        if currentStatusKind == .preparingDocument {
            setStatus(.none)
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
                setStatus(.none)
            } else {
                documentSlot = MaterialSlot(
                    text: source.string,
                    originalURL: nil,
                    provenance: "user-edited-fallback-sample",
                    displayName: "sample.md",
                    resources: []
                )
                setStatus(.key("Kept your existing fragment separately. Switch to Failed fragment to view it, or Restore Previous Document."))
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
        let shouldAdoptDiagnosticsChoice: Bool
        if incoming.diagnosticsEditRevision > draft.diagnosticsEditRevision {
            shouldAdoptDiagnosticsChoice = true
        } else if incoming.diagnosticsEditRevision < draft.diagnosticsEditRevision {
            shouldAdoptDiagnosticsChoice = false
        } else if draft.explicitDiagnosticsChoice {
            // Preserve the materials window's own explicit inclusion choice when parent snapshot is no newer (H9-35).
            shouldAdoptDiagnosticsChoice = false
        } else {
            shouldAdoptDiagnosticsChoice = incoming.explicitDiagnosticsChoice
                || (incoming.includeDiagnostics != draft.includeDiagnostics)
        }
        if shouldAdoptDiagnosticsChoice {
            if draft.includeDiagnostics != incoming.includeDiagnostics ||
                draft.diagnosticsEditRevision != incoming.diagnosticsEditRevision {
                draft.includeDiagnostics = incoming.includeDiagnostics
                draft.diagnosticsEditRevision = max(draft.diagnosticsEditRevision, incoming.diagnosticsEditRevision)
                draft.explicitDiagnosticsChoice = draft.explicitDiagnosticsChoice || incoming.explicitDiagnosticsChoice
                changed = true
            }
        }
        // Synchronize diagnostic *content* independently from inclusion choice so Reset Diagnostics
        // and Clear Settings History always propagate to open children even when explicit inclusion is set (H11-01).
        let shouldAdoptDiagnosticsContent: Bool
        if incoming.diagnosticsContentRevision > draft.diagnosticsContentRevision {
            shouldAdoptDiagnosticsContent = true
        } else if incoming.diagnosticsContentRevision < draft.diagnosticsContentRevision {
            shouldAdoptDiagnosticsContent = false
        } else if shouldAdoptDiagnosticsChoice || !draft.explicitDiagnosticsChoice {
            shouldAdoptDiagnosticsContent = (incoming.customDiagnostics != draft.customDiagnostics)
        } else {
            shouldAdoptDiagnosticsContent = false
        }
        if shouldAdoptDiagnosticsContent {
            if draft.customDiagnostics != incoming.customDiagnostics ||
                draft.diagnosticsContentRevision != incoming.diagnosticsContentRevision {
                draft.customDiagnostics = incoming.customDiagnostics
                draft.diagnosticsContentRevision = max(draft.diagnosticsContentRevision, incoming.diagnosticsContentRevision)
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
        setStatus(.none)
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
            setStatus(.key("This is the file selected now, not a verified snapshot from the failure."))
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
            setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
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
        setStatus(.preparingDocument)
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
            setStatus(.key("Choose a document first to resolve its referenced resources."))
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
                    let hadZIP = (self.zipCommitArbiter != nil) || (self.packageURL != nil)
                    currentDoc.resources = selectedURLs
                    self.documentSlot = currentDoc
                    self.clearOperationFailure()
                    self.invalidatePendingZIP()
                    if !hadZIP, case .key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", _) = self.currentStatusKind {
                        self.setStatus(.none)
                    }
                    self.updateFiles()
                    self.updateActionAvailability()
                    completion?(true)
                } else {
                    self.setStatus(.key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", tone: .error))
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
            setStatus(.key("Choose a document first to resolve its referenced resources."))
            return
        }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false; panel.directoryURL = originalURL.deletingLastPathComponent()
        guard panel.runModal() == .OK else { return }
        applyResourceSelectionAsync(panel.urls)
    }

    @objc func removeResources() {
        let hadZIP = (zipCommitArbiter != nil) || (packageURL != nil)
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
        clearOperationFailure()
        invalidatePendingZIP()
        if !hadZIP {
            if case .key("Select only files referenced by this document inside its folder, without symbolic links, within the 20 MB limit.", _) = currentStatusKind {
                setStatus(.none)
            } else if case .key("Choose a document first to resolve its referenced resources.", _) = currentStatusKind {
                setStatus(.none)
            }
        }
        updateFiles()
        updateActionAvailability()
    }

    private func updateFiles() {
        let currentResources = activeSlot?.resources ?? []
        files.stringValue = ErrorFeedback.text("Selected resources:") + " " + (currentResources.isEmpty ? "0" : currentResources.map(\.lastPathComponent).joined(separator: ", "))
    }

    /// Runs frozen package preparation and ZIP compression off the main thread, guarded by revision,
    /// selection revision, closure, destination-ordered publication, and atomic pre-commit arbitration
    /// so obsolete or cancelled writes can never replace a newer confirmed selection (H6-05, H10-48, H11-02).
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
        let customWriterWithDigest = zipWriterWithDigestForTesting
        let customWriter = zipWriterForTesting
        let detachedPresenter = detachedZIPSaveFailurePresenterForTesting
        updateActionAvailability()
        setStatus(.key("Preparing ZIP…"))

        func presentDetachedZIPFailure(_ writeError: Error, destination: URL) {
            let failureIncident = ErrorFeedback.capture(.general, error: writeError, stage: "material-package")
            let retryZIPSave: () -> Void = {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "FluxMarkdown-reproduction.zip"
                panel.allowedFileTypes = ["zip"]
                guard panel.runModal() == .OK, let retryURL = panel.url else { return }
                DestinationPublicationQueue.shared.enqueueConfirmedWriteWithOutcome(to: retryURL) { isSuperseded, done in
                    guard !isSuperseded() else { done(.superseded); return }
                    let retryResult = Result {
                        _ = try package.writeZIP(to: retryURL, shouldCancel: isSuperseded, compressorURL: compressor)
                    }
                    switch retryResult {
                    case .success:
                        done(.succeeded)
                    case .failure(let retryErr):
                        done(.failed)
                        DispatchQueue.main.async {
                            presentDetachedZIPFailure(retryErr, destination: retryURL)
                        }
                    }
                }
            }
            if let detachedPresenter {
                detachedPresenter(failureIncident, destination, writeError, retryZIPSave)
            } else if !FeedbackPanelStyle.isRunningUnderXCTest {
                ErrorFeedback.present(
                    failureIncident,
                    guidance: "Could not save the reproduction ZIP. Choose another folder to retry saving this package.",
                    recoveryTitle: "Choose Another Folder",
                    recovery: retryZIPSave
                )
            }
        }

        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithOutcome(to: url) { [weak self] isSuperseded, releaseQueue in
            let result: Result<(url: URL, digest: String), Error> = Result {
                if arbiter.isCancelled {
                    throw CancellationError()
                }
                if isSuperseded() {
                    throw DestinationSupersededError()
                }
                let beforeCommit: () -> Bool = {
                    !isSuperseded() && arbiter.tryBeginCommit()
                }
                // Bind Show ZIP verification strictly to the exact staged archive digest returned by
                // `writeZIP` BEFORE/AT atomic publication — never trust a post-publish destination readback
                // that another process could have replaced in between (H12-14).
                let stagedDigest: String
                if let customWriterWithDigest {
                    stagedDigest = try customWriterWithDigest(package, url, { arbiter.isCancelled || isSuperseded() }, beforeCommit)
                } else if let customWriter {
                    try customWriter(package, url, { arbiter.isCancelled || isSuperseded() }, beforeCommit)
                    let writtenBytes = try BoundedFileReader.read(url, maxBytes: FeedbackAttachmentJob.maxArchiveBytes, rejectSymlink: true)
                    stagedDigest = FeedbackAttachmentClient.digest(writtenBytes)
                } else {
                    stagedDigest = try package.writeZIP(
                        to: url,
                        shouldCancel: { arbiter.isCancelled || isSuperseded() },
                        beforeCommit: beforeCommit,
                        compressorURL: compressor
                    )
                }
                arbiter.markCommitted()
                return (url, stagedDigest)
            }
            switch result {
            case .success:
                releaseQueue(.succeeded)
            case .failure(is DestinationSupersededError):
                releaseQueue(.superseded)
            case .failure(is CancellationError):
                releaseQueue(.cancelled)
            case .failure:
                releaseQueue(.failed)
            }
            DispatchQueue.main.async {
                guard let self else {
                    // Window closed after destination confirmation: keep confirmed write alive and
                    // surface any real I/O failure through a surviving recoverable owner (H14-13).
                    if case .failure(let writeError) = result,
                       !(writeError is CancellationError),
                       !(writeError is DestinationSupersededError) {
                        presentDetachedZIPFailure(writeError, destination: url)
                    }
                    completion?(result.map(\.url))
                    return
                }
                if self.zipCommitArbiter === arbiter { self.zipCommitArbiter = nil }
                let stillCurrent = !self.isClosed
                    && !self.isChoosingDocument
                    && self.zipOperationRevision == capturedOpRev
                    && self.resourceSelectionRevision == targetSelectionRev
                if !stillCurrent {
                    // If the confirmed write finished after close or selection edit, surface real
                    // failures through a surviving owner and report committed saves accurately (H10-48, H11-02, H14-13).
                    switch result {
                    case .success(let saved):
                        if !self.isClosed && self.packageURL == nil {
                            self.setStatus(.key("Previous ZIP write finished before cancellation. Save a new ZIP for your updated selection."))
                        }
                        self.updateActionAvailability()
                        completion?(.success(saved.url))
                    case .failure(let writeError) where !(writeError is CancellationError) && !(writeError is DestinationSupersededError):
                        self.updateActionAvailability()
                        presentDetachedZIPFailure(writeError, destination: url)
                        completion?(.failure(writeError))
                    default:
                        self.updateActionAvailability()
                        completion?(.failure(CancellationError()))
                    }
                    return
                }
                switch result {
                case .success(let saved):
                    self.packageURL = saved.url
                    self.packageDigestSHA256 = saved.digest
                    self.packageSelectionRevision = targetSelectionRev
                    self.clearOperationFailure()
                    self.setStatus(.key("ZIP prepared locally. Attach it on GitHub; it has not been uploaded.", tone: .success))
                    self.updateActionAvailability()
                    completion?(.success(saved.url))
                case .failure(is DestinationSupersededError):
                    // Another window took ownership of the destination while this window's operation stayed
                    // current: clear the Preparing status with an explicit terminal superseded message (H12-24).
                    self.setStatus(.key("Another save replaced that destination. Click Save Reproduction ZIP… to save to another location."))
                    self.updateActionAvailability()
                    completion?(.failure(CancellationError()))
                case .failure(let error as CancellationError):
                    if self.currentStatusKind == .key("Preparing ZIP…") {
                        self.setStatus(.key("Another save replaced that destination. Click Save Reproduction ZIP… to save to another location."))
                    }
                    self.updateActionAvailability()
                    completion?(.failure(error))
                case .failure(let error):
                    self.setStatus(.key("Could not prepare the ZIP. Remove resources, use a smaller sample, or choose another save location. Your report is preserved."))
                    self.recordOperationFailure(ErrorFeedback.capture(.general, error: error, stage: "material-package"))
                    self.updateActionAvailability()
                    completion?(.failure(error))
                }
            }
        }
    }

    @objc private func saveZIP() {
        guard !isChoosingDocument, !isValidatingResources else { return }
        // Merge any parent general-report redactions or diagnostics opt-out BEFORE packaging (H10-02).
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        guard let slot = activeSlot else {
            setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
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
        prepareZIPArbiter?.tryCancelBeforeCommit()
        let arbiter = ZIPCommitArbiter()
        prepareZIPArbiter = arbiter
        updateActionAvailability()
        setStatus(.key("Preparing ZIP…"))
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
                if self.prepareZIPArbiter === arbiter { self.prepareZIPArbiter = nil }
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
                    self.setStatus(.key("Could not prepare the ZIP. Remove resources, use a smaller sample, or choose another save location. Your report is preserved."))
                    self.recordOperationFailure(ErrorFeedback.capture(.general, error: error, stage: "material-package"))
                case .success(let package):
                    // Re-sync live parent edits before review so diagnostics removed during prepare are never saved (H10-02).
                    if self.syncFromLiveParent() {
                        self.setStatus(.key("Diagnostics updated in the report window. Review and click Save Reproduction ZIP… again."))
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
                        self.setStatus(.none)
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
                        self.setStatus(.none)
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
              let expectedDigest = packageDigestSHA256,
              packageSelectionRevision == resourceSelectionRevision else {
            setStatus(.key("Save a ZIP first, then attach it from Finder."))
            return
        }
        let capturedSelectionRev = resourceSelectionRevision
        let revealer = fileRevealerForTesting ?? { target in
            NSWorkspace.shared.activateFileViewerSelecting([target])
        }
        // Verify on-disk ZIP digest off-main BEFORE revealing, preserving typed read errors and
        // attaching contextual failure controls on mismatch or read failure (H11-02, H13-27).
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome: ZIPVerificationOutcome = {
                do {
                    let data = try BoundedFileReader.read(url, maxBytes: FeedbackAttachmentJob.maxArchiveBytes, rejectSymlink: true)
                    return FeedbackAttachmentClient.digest(data) == expectedDigest ? .valid : .changed
                } catch {
                    return .readFailed(error)
                }
            }()
            DispatchQueue.main.async {
                guard let self, !self.isClosed,
                      self.packageURL == url,
                      self.packageDigestSHA256 == expectedDigest,
                      self.resourceSelectionRevision == capturedSelectionRev else { return }
                switch outcome {
                case .valid:
                    revealer(url)
                case .changed:
                    self.packageURL = nil
                    self.packageDigestSHA256 = nil
                    self.packageSelectionRevision = 0
                    self.setStatus(.key("The saved ZIP file changed or is no longer available. Save a new ZIP before revealing it.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, reason: .invalidInput, stage: "material-zip-verify"))
                    self.updateActionAvailability()
                case .readFailed(let error):
                    self.packageURL = nil
                    self.packageDigestSHA256 = nil
                    self.packageSelectionRevision = 0
                    self.setStatus(.key("Could not read the saved ZIP file. Check permissions or save a new ZIP before revealing it.", tone: .error))
                    self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: error, stage: "material-zip-verify"))
                    self.updateActionAvailability()
                }
            }
        }
    }

    @objc func openPage() {
        guard !isChoosingDocument, !isValidatingResources else { return }
        // Merge any parent general-report redactions, resets, or diagnostics opt-out BEFORE handing off (H10-02, H11-01).
        _ = syncFromLiveParent()
        commitCurrentEditorText()
        guard let slot = activeSlot else {
            setStatus(.key("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample."))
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
        handoff.diagnosticsContentRevision = draft.diagnosticsContentRevision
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

    /// Saves the active draft text directly as plain UTF-8 Markdown independent of the 20 MiB
    /// upload ZIP budget so oversized edits can always be preserved locally (H13-12).
    private func savePlainTextDraft(completion: ((Bool) -> Void)? = nil) {
        commitCurrentEditorText()
        let text = activeSlot?.text ?? source.string
        let defaultName = activeSlot?.displayName ?? "FluxMarkdown-draft.md"
        let destination: URL?
        if let provider = savePlainTextDestinationProviderForTesting {
            destination = provider()
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = defaultName
            destination = panel.runModal() == .OK ? panel.url : nil
        }
        guard let url = destination else {
            completion?(false)
            return
        }
        plainTextSaveAttemptID &+= 1
        let capturedSaveAttempt = plainTextSaveAttemptID
        let capturedSelectionRev = resourceSelectionRevision
        let capturedErrorRev = operationFailureRevision
        let writer = plainTextFileWriterForTesting ?? { body, dest in
            try PrivateFileWriter.writeAtomic(Data(body.utf8), to: dest)
        }
        DestinationPublicationQueue.shared.enqueueConfirmedWriteWithOutcome(to: url) { [weak self] isSuperseded, done in
            guard !isSuperseded() else {
                done(.superseded)
                DispatchQueue.main.async { completion?(false) }
                return
            }
            let writeResult = Result { try writer(text, url) }
            switch writeResult {
            case .success:
                done(.succeeded)
            case .failure:
                done(.failed)
            }
            DispatchQueue.main.async {
                guard let self else {
                    completion?(false)
                    return
                }
                let isLatestAttempt = !self.isClosed && self.plainTextSaveAttemptID == capturedSaveAttempt
                switch writeResult {
                case .success:
                    // Preserve any newer failure (e.g. failed document choice) and avoid claiming newer
                    // edits are saved in an earlier plain-text snapshot (H14-15).
                    if isLatestAttempt && self.operationFailureRevision == capturedErrorRev {
                        if self.resourceSelectionRevision == capturedSelectionRev {
                            self.clearOperationFailure()
                            self.setStatus(.key("Saved draft text locally.", tone: .success))
                        } else {
                            self.setStatus(.key("Saved previous draft snapshot locally. Current edits are not in that file."))
                        }
                    }
                    completion?(true)
                case .failure(let error):
                    if isLatestAttempt {
                        self.setStatus(.key("Could not save the draft text. Choose another save location or keep this window open.", tone: .error))
                        self.recordOperationFailure(ErrorFeedback.capture(.fileRead, error: error, stage: "material-plain-save"))
                    }
                    completion?(false)
                }
            }
        }
    }

    private func canOfferZIPForActiveSlot() -> Bool {
        guard let slot = activeSlot else { return false }
        let modeName = (activeModeIndex == 1 && slot.provenance != "user-edited-fallback-sample") ? "document" : "sample"
        let includeDiag = include.state == .on
        let diagReport = includeDiag ? draft.report : ""
        let limit = Self.zipInputLimitForTesting ?? FeedbackReproduction.inputLimit
        // Share the exact package budget calculation (including manifest.json and selected resources)
        // so the close prompt never offers a ZIP guaranteed to fail at the boundary (H14-14).
        return FeedbackReproduction.fitsWithinPackageBudget(
            source: slot.text,
            mode: modeName,
            diagnostics: diagReport,
            incident: draft.incident.id,
            originalURL: slot.originalURL,
            resources: slot.resources,
            provenance: slot.provenance + "-reviewable-editable-copy",
            limit: limit
        )
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        pendingCloseDisposition = .none
        let state = currentPreservedStateSnapshot()
        guard state.approximateByteSize > Self.maxPreservedByteBudget else {
            return true
        }
        // Try spilling to private bounded disk storage first (without overwriting a protected unreadable
        // primary spill file or deleting another incident's sole saved draft, H14-01, H14-02).
        if Self.writeSpillState(state, for: draft.incident.id, preserveProtectedPrimary: hasProtectedUnreadableSpill) {
            Self.preservedStates.removeValue(forKey: draft.incident.id)
            Self.preservedOrder.removeAll { $0 == draft.incident.id }
            if !hasProtectedUnreadableSpill {
                try? FileManager.default.removeItem(at: Self.secondarySpillFileURL(for: draft.incident.id))
            }
            pendingCloseDisposition = .alreadyPreserved
            return true
        }
        let offerZIP = canOfferZIPForActiveSlot()
        let hasPopulatedText = !(activeSlot?.text ?? source.string).isEmpty
        let offerPlainText = hasPopulatedText || !offerZIP
        Self.lastOversizedCloseOfferedZIPForTesting = offerZIP
        Self.lastOversizedCloseOfferedPlainTextForTesting = offerPlainText
        let choice: OversizedCloseChoice
        if let hook = Self.confirmOversizedCloseAlertForTesting {
            choice = hook(self)
        } else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = ErrorFeedback.text("Reproduction materials are too large to archive automatically")
            if offerZIP {
                alert.informativeText = ErrorFeedback.text("Save a Reproduction ZIP or plain text first, keep this window open, or close and discard these oversized edits.")
                alert.addButton(withTitle: ErrorFeedback.text("Keep Open"))
                alert.addButton(withTitle: ErrorFeedback.text("Save Reproduction ZIP…"))
                alert.addButton(withTitle: ErrorFeedback.text("Save Plain Text…"))
                alert.addButton(withTitle: ErrorFeedback.text("Discard Edits"))
                switch alert.runModal() {
                case .alertSecondButtonReturn: choice = .saveZIP
                case .alertThirdButtonReturn: choice = .savePlainText
                case NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1): choice = .discardAndClose
                default: choice = .keepOpen
                }
            } else {
                alert.informativeText = ErrorFeedback.text("This selection exceeds the 20 MB ZIP limit. Save the active draft as plain text, keep this window open, or discard edits.")
                alert.addButton(withTitle: ErrorFeedback.text("Keep Open"))
                alert.addButton(withTitle: ErrorFeedback.text("Save Plain Text…"))
                alert.addButton(withTitle: ErrorFeedback.text("Discard Edits"))
                switch alert.runModal() {
                case .alertSecondButtonReturn: choice = .savePlainText
                case .alertThirdButtonReturn: choice = .discardAndClose
                default: choice = .keepOpen
                }
            }
        }
        switch choice {
        case .keepOpen:
            pendingCloseDisposition = .none
            return false
        case .saveZIP:
            pendingCloseDisposition = .none
            DispatchQueue.main.async { [weak self] in self?.saveZIP() }
            return false
        case .savePlainText:
            pendingCloseDisposition = .none
            DispatchQueue.main.async { [weak self] in self?.savePlainTextDraft() }
            return false
        case .discardAndClose:
            // Record explicit one-shot discard disposition and retire any older RAM/disk copy so
            // `windowWillClose` never writes discarded content back to disk (H13-11).
            pendingCloseDisposition = .discard
            hasProtectedUnreadableSpill = false
            Self.preservedStates.removeValue(forKey: draft.incident.id)
            Self.preservedOrder.removeAll { $0 == draft.incident.id }
            try? FileManager.default.removeItem(at: Self.spillFileURL(for: draft.incident.id))
            try? FileManager.default.removeItem(at: Self.secondarySpillFileURL(for: draft.incident.id))
            return true
        }
    }

    func windowWillClose(_ notification: Notification) {
        let disposition = pendingCloseDisposition
        pendingCloseDisposition = .none
        switch disposition {
        case .alreadyPreserved:
            break
        case .discard:
            Self.preservedStates.removeValue(forKey: draft.incident.id)
            Self.preservedOrder.removeAll { $0 == draft.incident.id }
            try? FileManager.default.removeItem(at: Self.spillFileURL(for: draft.incident.id))
            try? FileManager.default.removeItem(at: Self.secondarySpillFileURL(for: draft.incident.id))
        case .none:
            _ = preserveSlotsForIncident()
        }
        isClosed = true
        isChoosingDocument = false
        clearBusyDocumentStatus()
        validatingResourceSelectionRevision = nil
        activeDocumentChooseToken &+= 1
        resourceSelectionRevision &+= 1
        // Only cancel pre-confirmation ZIP preparation on close; let an already-confirmed
        // post-Save-Panel immutable file write finish independently via DestinationPublicationQueue (H14-13).
        invalidatePendingZIP(clearStatusMessage: false, cancelConfirmedWrite: false)
        // Release closed window controller immediately after archiving slots so burst opens never leak memory (H11-20).
        if Self.retained[draft.incident.id] === self {
            Self.retained.removeValue(forKey: draft.incident.id)
        }
    }
}
