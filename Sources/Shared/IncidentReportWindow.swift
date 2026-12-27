import AppKit
import UniformTypeIdentifiers

private final class AttachmentPrepareCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

final class IncidentReportWindow: NSWindowController, NSWindowDelegate, NSTextViewDelegate {
    private struct ConsentSnapshot: Equatable {
        let includeDocument: Bool
        let shareAttachment: Bool
        let includeDiagnostics: Bool
        let document: String?
        let mode: String
        let resources: [URL]
        let notes: String
        let customDiagnostics: String?
        let materialRevision: UInt64
        let fingerprint: String?
        let zipSHA256: String?
    }

    private struct ReviewedPackage: Equatable {
        let url: URL
        let fingerprint: String
        let zipSHA256: String
        let selection: ConsentSnapshot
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
    private let disclosure = NSButton()
    private let diagnosticsIndicator = NSImageView()
    private let failureActions = NSStackView()
    private let attachmentInfo = ObservedStatusLabel(wrappingLabelWithString: "")
    private let attachmentIconView = NSImageView()
    private let includeFile = NSButton(checkboxWithTitle: ErrorFeedback.text("Include current document"), target: nil, action: nil)
    private let revealFile = NSButton(title: ErrorFeedback.text("Review Attachment…"), target: nil, action: nil)
    private let chooseFileButton = NSButton(title: ErrorFeedback.text("Choose Another Document…"), target: nil, action: nil)
    private let includeDiagnosticsCheckbox = NSButton(checkboxWithTitle: ErrorFeedback.text("Include diagnostics"), target: nil, action: nil)
    private let shareFile = NSButton(checkboxWithTitle: ErrorFeedback.text("Share attachment download link publicly"), target: nil, action: nil)
    private var statusBanner: FeedbackStatusBanner?
    private var collapsedPreferredHeight: CGFloat = 580
    private var activePrepareToken: UUID?
    private var activePrepareCancel: AttachmentPrepareCancellationToken?
    private var activePrepareTimeoutWorkItem: DispatchWorkItem?
    private var isPreparingAttachment: Bool { activePrepareToken != nil }
    /// Test-injectable logical deadline for attachment ZIP preparation (Q14-10).
    var attachmentPrepareTimeoutForTesting: TimeInterval?
    private let defaultAttachmentPrepareTimeout: TimeInterval = 20.0
    private var activeDocumentReplaceToken: UUID?
    private var activeDocumentReplaceTimeoutWorkItem: DispatchWorkItem?
    private var isReplacingDocument: Bool { activeDocumentReplaceToken != nil }
    /// Test-injectable logical deadline for document replacement reads (Q13-11).
    var documentReplaceTimeoutForTesting: TimeInterval?
    private let defaultDocumentReplaceTimeout: TimeInterval = 15.0
    private var saveReportAttemptID: UInt64 = 0
    private var statusErrorRevision: UInt64 = 0
    private var deleteStatusErrorRevision: UInt64? = nil
    private var activeVerifyToken: UUID?
    private var activeVerifyCancel: AttachmentPrepareCancellationToken?
    private var activeVerifyTimeoutWorkItem: DispatchWorkItem?
    private var verifyingReviewedResources: Bool { activeVerifyToken != nil }
    /// Test-injectable logical deadline for final attachment verification before upload (Q15-11).
    var attachmentVerifyTimeoutForTesting: TimeInterval?
    /// Test-injectable logical deadline for journal lock + staging inside `FeedbackAttachmentCoordinator.prepare` (Q16-07).
    var attachmentJournalPrepareTimeoutForTesting: TimeInterval?
    private var pendingPrepareRebuildAfterSlotRelease = false
    private var uploadTask: Task<Void, Never>?
    /// Retains browser-launch failure state across note edits / diagnostics toggles until retry succeeds (H7-16).
    private var browserLaunchFailed = false
    /// Distinguishes an unconfirmed direct-launch timeout from a confirmed failure (Q21-07).
    private var browserLaunchUnconfirmed = false
    /// Preserves the failing Quick Look transport (`.directGitHub` vs `.hostReview`) so status copy
    /// accurately directs users to either their browser or FluxMarkdown (QS-11).
    private var browserLaunchDeliveryTransport: ErrorFeedback.QuickLookFeedbackTransport = .directGitHub
    /// Monotonic attempt token of the latest browser launch failure so an older delayed browser
    /// confirmation never clears a newer browser failure (Q34-08).
    private var latestBrowserLaunchFailureToken: UInt64 = 0
    /// Retains unresolved reply-tracking warning across ordinary note/diagnostic edits until
    /// tracking registration succeeds or is explicitly dismissed/superseded (Q29-20).
    private var replyTrackingPending = false
    /// Retains honest host-handoff outcome (failed vs unconfirmed timeout) for Quick Look host actions (Q20-08).
    private var hostHandoffFailure: ErrorFeedback.QuickLookHostHandoffFailure?
    /// QS-15: Records the latest confirmed host-handoff attempt token per action even when no
    /// failure banner was visible, so a late older failure can never reopen recovery after success.
    private var latestConfirmedHostHandoffTokenByAction: [ErrorFeedback.QuickLookHostHandoffAction: UInt64] = [:]
    /// Tracks local Quick Look payload-size validation failure independently from `hostHandoffFailure`
    /// so shortening notes restores "Continue in FluxMarkdown" without losing the pending action (Q26-10, Q29-27).
    private var quickLookPayloadSizeValidationAction: ErrorFeedback.QuickLookFeedbackTransport?
    private var quickLookPayloadSizeViolation: ErrorFeedback.QuickLookPayloadLimitViolation?
    private let hostHandoffRetryButton = NSButton(title: ErrorFeedback.text("Continue in FluxMarkdown"), target: nil, action: nil)
    private var saveReportButton: NSButton?
    private let manualCopyText = NSTextView()
    private var manualCopyBox: FeedbackTextEditorBox?
    internal var hostHandoffRetryButtonForTesting: NSButton { hostHandoffRetryButton }
    internal var manualCopyTextForTesting: String { manualCopyText.string }
    internal var isManualCopyFallbackHiddenForTesting: Bool { manualCopyBox?.isHidden ?? true }
    private final class FlippedPanelDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    private enum DeleteJobBindingState: Equatable {
        case none
        case keyed(String)
        case transientReadFailure
        case corruptJournal
    }

    /// Computes initial and minimum review-panel sizes that fit compact displays (e.g. 640pt height) (H10-53).
    static func fittedWindowGeometry(forVisibleFrame visibleFrame: NSRect) -> (initialSize: NSSize, minSize: NSSize) {
        let maxW = max(460, floor(visibleFrame.width - 40))
        let maxH = max(360, floor(visibleFrame.height - 60))
        let minW = min(520, maxW)
        let minH = min(440, maxH)
        let initW = min(560, maxW)
        let initH = min(600, maxH)
        return (
            initialSize: NSSize(width: max(initW, minW), height: max(initH, minH)),
            minSize: NSSize(width: minW, height: minH)
        )
    }

    private let submit = NSButton()
    private let deleteAttachment = NSButton()
    private let manageAttachmentsButton = NSButton()
    private let restoreArchivedNotesButton = NSButton()
    private var pendingConsent: ConsentSnapshot?
    private var reviewedPackage: ReviewedPackage?
    /// Tracks temporary preparation ZIP URLs created by this window so superseded or abandoned
    /// temporary UUID directories are retired promptly instead of accumulating without bound (Q8-09).
    private var ownedTemporaryAttachmentURLs: Set<URL> = []

    private func cancelActivePrepare() {
        activePrepareTimeoutWorkItem?.cancel()
        activePrepareTimeoutWorkItem = nil
        activePrepareCancel?.cancel()
        activePrepareCancel = nil
        activePrepareToken = nil
    }

    private func cancelActiveVerify() {
        activeVerifyTimeoutWorkItem?.cancel()
        activeVerifyTimeoutWorkItem = nil
        activeVerifyCancel?.cancel()
        activeVerifyCancel = nil
        activeVerifyToken = nil
    }

    private func adoptOwnedTemporaryAttachment(_ url: URL) {
        let rootStd = IncidentDraft.attachmentDirectory.standardizedFileURL.path
        let rootPrefix = rootStd.hasSuffix("/") ? rootStd : rootStd + "/"
        if url.standardizedFileURL.path.hasPrefix(rootPrefix) {
            if ownedTemporaryAttachmentURLs.insert(url).inserted {
                IncidentDraft.retainActiveTemporaryAttachmentDirectory(for: url)
            }
        }
        retireSupersededTemporaryAttachments(keeping: url)
    }

    private func retireSupersededTemporaryAttachments(keeping keepURL: URL?) {
        let keepPath = keepURL?.standardizedFileURL.path
        let toRemove = ownedTemporaryAttachmentURLs.filter { $0.standardizedFileURL.path != keepPath }
        for url in toRemove {
            ownedTemporaryAttachmentURLs.remove(url)
            IncidentDraft.releaseActiveTemporaryAttachmentDirectory(for: url)
            IncidentDraft.retireTemporaryAttachment(at: url)
        }
    }
    /// Preserves the last reviewed per-resource digests across description edits so changed on-disk
    /// resource bytes cannot bypass renewed confirmation when the ZIP is rebuilt (H01).
    private var reviewedResourceDigests: [String: String]?
    /// Concurrent bounded metadata-inspection pool so a stalled journal inspection on one incident
    /// never deadlocks editing or blocks unrelated report windows (Q22-43).
    private static let attachmentIOQueue = DispatchQueue(
        label: "com.xykong.Markdown.FeedbackAttachmentIO",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let attachmentInspectionGate = DispatchSemaphore(value: 4)
    /// Configurable deadline for off-main attachment metadata reads (Q22-43).
    var metadataInspectionTimeoutForTesting: TimeInterval?
    static var defaultMetadataInspectionTimeoutForTesting: TimeInterval?
    private let defaultMetadataInspectionTimeout: TimeInterval = 5.0
    /// True when this fallback report window is hosted inside the sandboxed Quick Look extension,
    /// where `FeedbackUploads` write access and attachment receipt transport are unavailable (Q22-40).
    let isQuickLookFallback: Bool
    /// Tracks whether the user was explicitly informed an old saved receipt expired and can now
    /// initiate a replacement upload on their next Continue activation (Q22-44).
    private var allowReplacementUploadAfterExpiry = false
    /// Optional hook invoked right before default expectation-checked Save Report write (Q22-01).
    var beforeSaveReportWriteHookForTesting: ((URL) -> Void)?
    /// Dedicated bounded concurrent queue for reading user-selected replacement documents so a
    /// stalled volume cannot block attachment metadata inspection in this or other report windows (Q13-11).
    private static let documentReplaceQueue = DispatchQueue(
        label: "com.xykong.Markdown.FeedbackDocumentReplace",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let documentReplaceCapLock = NSLock()
    private static var activeDocumentReplacePhysicalReads = 0
    private static let maxConcurrentDocumentReplaceReads = 4
    /// Dedicated bounded concurrent queue for attachment ZIP preparation so one stalled volume
    /// never blocks unrelated report windows, while per-incident and global caps prevent unbounded
    /// worker accumulation (Q7-21, Q14-10).
    private static let attachmentPrepareQueue = DispatchQueue(
        label: "com.xykong.Markdown.FeedbackAttachmentPrepare",
        qos: .utility,
        attributes: .concurrent
    )
    private final class WeakAttachmentPrepareWaiter {
        weak var window: IncidentReportWindow?
        init(_ window: IncidentReportWindow) { self.window = window }
    }
    private static let attachmentPrepareCapLock = NSLock()
    private static var activeAttachmentPrepareTotal = 0
    private static var activeAttachmentPreparesByIncident: [UUID: Int] = [:]
    private static var pendingAttachmentPrepareWaiters: [WeakAttachmentPrepareWaiter] = []
    private static let maxConcurrentAttachmentPreparesTotal = 4
    private static let maxConcurrentAttachmentPreparesPerIncident = 2

    private static func tryAcquireAttachmentPrepareSlot(
        for incidentID: UUID,
        registerWaiterIfBusy waiter: IncidentReportWindow? = nil
    ) -> Bool {
        attachmentPrepareCapLock.lock()
        defer { attachmentPrepareCapLock.unlock() }
        guard activeAttachmentPrepareTotal < maxConcurrentAttachmentPreparesTotal,
              (activeAttachmentPreparesByIncident[incidentID] ?? 0) < maxConcurrentAttachmentPreparesPerIncident else {
            if let waiter {
                pendingAttachmentPrepareWaiters.removeAll { $0.window == nil }
                if !pendingAttachmentPrepareWaiters.contains(where: { $0.window === waiter }) {
                    pendingAttachmentPrepareWaiters.append(WeakAttachmentPrepareWaiter(waiter))
                }
            }
            return false
        }
        activeAttachmentPrepareTotal += 1
        activeAttachmentPreparesByIncident[incidentID, default: 0] += 1
        return true
    }

    private static func releaseAttachmentPrepareSlot(for incidentID: UUID) -> [IncidentReportWindow] {
        attachmentPrepareCapLock.lock()
        activeAttachmentPrepareTotal = max(0, activeAttachmentPrepareTotal - 1)
        let rem = (activeAttachmentPreparesByIncident[incidentID] ?? 1) - 1
        if rem <= 0 {
            activeAttachmentPreparesByIncident.removeValue(forKey: incidentID)
        } else {
            activeAttachmentPreparesByIncident[incidentID] = rem
        }
        pendingAttachmentPrepareWaiters.removeAll { $0.window == nil }
        let waiters: [IncidentReportWindow]
        if activeAttachmentPrepareTotal < maxConcurrentAttachmentPreparesTotal {
            waiters = pendingAttachmentPrepareWaiters.compactMap(\.window)
            pendingAttachmentPrepareWaiters.removeAll()
        } else {
            waiters = []
        }
        attachmentPrepareCapLock.unlock()
        return waiters
    }

    private func resumeDeferredPrepareAfterSlotRelease() {
        guard !isClosed, !isQuickLookFallback, pendingPrepareRebuildAfterSlotRelease else { return }
        pendingPrepareRebuildAfterSlotRelease = false
        if draft.includeDocument && uploadTask == nil && !isReplacingDocument && !isPreparingAttachment {
            prepareAttachment(consent: nil, deferIfSlotBusy: true)
        }
    }

    /// Dedicated bounded concurrent queue for final pre-upload ZIP and resource verification so
    /// a stalled volume never blocks unrelated windows or accumulates unbounded workers (Q15-11).
    private static let attachmentVerifyQueue = DispatchQueue(
        label: "com.xykong.Markdown.FeedbackAttachmentVerify",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let attachmentVerifyCapLock = NSLock()
    private static var activeAttachmentVerifyTotal = 0
    private static var activeAttachmentVerifiesByIncident: [UUID: Int] = [:]
    private static let maxConcurrentAttachmentVerifiesTotal = 4
    private static let maxConcurrentAttachmentVerifiesPerIncident = 2

    private static func tryAcquireAttachmentVerifySlot(for incidentID: UUID) -> Bool {
        attachmentVerifyCapLock.lock()
        defer { attachmentVerifyCapLock.unlock() }
        guard activeAttachmentVerifyTotal < maxConcurrentAttachmentVerifiesTotal,
              (activeAttachmentVerifiesByIncident[incidentID] ?? 0) < maxConcurrentAttachmentVerifiesPerIncident else {
            return false
        }
        activeAttachmentVerifyTotal += 1
        activeAttachmentVerifiesByIncident[incidentID, default: 0] += 1
        return true
    }

    private static func releaseAttachmentVerifySlot(for incidentID: UUID) {
        attachmentVerifyCapLock.lock()
        activeAttachmentVerifyTotal = max(0, activeAttachmentVerifyTotal - 1)
        let rem = (activeAttachmentVerifiesByIncident[incidentID] ?? 1) - 1
        if rem <= 0 {
            activeAttachmentVerifiesByIncident.removeValue(forKey: incidentID)
        } else {
            activeAttachmentVerifiesByIncident[incidentID] = rem
        }
        attachmentVerifyCapLock.unlock()
    }
    private var displayedMaterialRevision: UInt64
    private var displayedTextEditRevision: UInt64
    private var displayedDiagnosticsEditRevision: UInt64
    private var displayedIncludeDiagnostics: Bool
    private var displayedDeleteJobState: DeleteJobBindingState = .none
    private var displayedDeleteJobKey: String? {
        if case .keyed(let key) = displayedDeleteJobState { return key }
        return nil
    }
    private var cachedMetadataInspection: FeedbackAttachmentMetadataInspection?
    private var metadataRefreshInFlight = false
    private var metadataRefreshQueued = false
    private var metadataRefreshQueuedForceRebind = false
    private var metadataRefreshGeneration: UInt64 = 0
    private var activeMetadataRefreshCompletions: [(FeedbackAttachmentMetadataInspection) -> Void] = []
    private var queuedMetadataRefreshCompletions: [(FeedbackAttachmentMetadataInspection) -> Void] = []
    private var lastRestoredArchivedBucket: String?
    private var pendingRefreshState: (invalidateConsent: Bool, failed: Bool?, unconfirmed: Bool, trackingPending: Bool?)?
    /// Test hook for explicit local-discard confirmation on confirmed-corrupt attachment metadata (H10-01).
    var confirmCorruptLocalDiscardForTesting: (() -> Bool)?
    private var lastObservedRevocationGeneration: UInt64
    private var isClosed = false
    private let status = ObservedStatusLabel(wrappingLabelWithString: "")
    private var jobsObserver: NSObjectProtocol?
    var onClose: (() -> Void)?
    /// Test hook invoked on the background verification queue before returning to MainActor (H03).
    var beforeVerifyCompleteForTesting: (() -> Void)?
    /// Test hook invoked when the terminal MainActor continuation of `verifyReviewedPackageAndUpload` finishes (B12-51).
    var onVerifyMainPathCompletedForTesting: (() -> Void)?
    /// Test hook observing whether `FeedbackAttachmentJob.prepare` ran off the main thread (S5-28/H5-12).
    var onPrepareThreadForTesting: ((Bool) -> Void)?
    var onPrepareWorkerCompletedForTesting: (() -> Void)?
    var onUploadStartForTesting: (() -> Void)?
    /// Test hook observing whether persisted attachment job/ZIP reads ran off the main thread (Q9-17).
    static var onPersistedJobReadForTesting: ((Bool) -> Void)?
    /// Test hook replacing off-main persisted metadata inspection for deterministic coalescing/delay tests (Q11-15).
    var metadataInspectorForTesting: ((UUID) -> FeedbackAttachmentMetadataInspection)?
    /// Global test hook replacing off-main persisted metadata inspection including initial `init(draft:)` fetch (Q11-15).
    static var defaultMetadataInspectorForTesting: ((UUID) -> FeedbackAttachmentMetadataInspection)?
    /// Test hook observing whether persisted metadata inspection ran off the main thread (Q11-15).
    static var onMetadataInspectThreadForTesting: ((Bool) -> Void)?
    /// Test hook to delay or mock reading a user-chosen replacement document (S2-01, H6-04).
    var documentReaderForTesting: ((URL) throws -> FeedbackReproduction.Snapshot)?

    /// Exposed internally for unit testing async prepare-replacement and restored-state behavior.
    var isPreparingForTesting: Bool { isPreparingAttachment }
    var isReplacingDocumentForTesting: Bool { isReplacingDocument }
    var isBrowserLaunchFailedForTesting: Bool { browserLaunchFailed }
    var isHostHandoffRetryButtonHiddenForTesting: Bool { hostHandoffRetryButton.isHidden }
    var hostHandoffFailureForTesting: ErrorFeedback.QuickLookHostHandoffFailure? { hostHandoffFailure }
    var isUploadingOrDeletingForTesting: Bool { uploadTask != nil }
    var isFailureActionsHiddenForTesting: Bool { failureActions.isHidden }
    var isSaveReportHiddenForTesting: Bool { saveReportButton?.isHidden ?? true }
    var shareAttachmentStateForTesting: Bool { shareFile.state == .on }
    var attachmentInfoTextForTesting: String { attachmentInfo.stringValue }
    var statusTextForTesting: String { status.stringValue }
    var isSubmitEnabledForTesting: Bool { submit.isEnabled }
    var submitAccessibilityHelpForTesting: String? { submit.accessibilityHelp() }
    var isRevealEnabledForTesting: Bool { revealFile.isEnabled }
    var isTechnicalHiddenForTesting: Bool { technical.isHidden }
    var includeDiagnosticsStateForTesting: Bool { includeDiagnosticsCheckbox.state == .on }
    var includeDocumentStateForTesting: Bool { includeFile.state == .on }
    var isDeleteAttachmentHiddenForTesting: Bool { deleteAttachment.isHidden }
    var deleteAttachmentTitleForTesting: String { deleteAttachment.title }
    var isManageAttachmentsHiddenForTesting: Bool { manageAttachmentsButton.isHidden }
    func clickManageAttachmentsForTesting() { openAttachmentManager() }
    var hasArchivedNotesRecoveryForTesting: Bool { !restoreArchivedNotesButton.isHidden && !draft.archivedUnrelatedJobNotes.isEmpty }
    func clickRestoreArchivedNotesForTesting() { restoreArchivedNotes() }
    func setShareAttachmentForTesting(_ enabled: Bool) {
        shareFile.state = enabled ? .on : .off
        toggleSharing(shareFile)
    }
    func beginChooseDocumentForTesting(_ url: URL) {
        applyChosenDocumentAsync(url)
    }
    var notesTextForTesting: String {
        get { notes.string }
        set {
            notes.string = newValue
            draft.notes = newValue
            draft.textEditRevision = ErrorFeedback.nextEditRevision(for: draft.incident.id)
            displayedTextEditRevision = draft.textEditRevision
        }
    }
    func clickSubmitForTesting() { openPage() }
    func clickDeleteForTesting() { revokeAttachment() }
    func clickCopyReportForTesting() { copyReport() }
    func clickHostHandoffRetryForTesting() { retryHostHandoffAction() }
    func setIncludeDocumentForTesting(_ enabled: Bool) {
        includeFile.state = enabled ? .on : .off
        toggleDocument(includeFile)
    }
    func setIncludeDiagnosticsForTesting(_ enabled: Bool) {
        includeDiagnosticsCheckbox.state = enabled ? .on : .off
        toggle(includeDiagnosticsCheckbox)
    }
    func clickToggleTechnicalForTesting() {
        disclosure.state = disclosure.state == .on ? .off : .on
        toggleTechnical(disclosure)
    }
    func simulateNotesEditForTesting(_ text: String) {
        notes.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: notes))
    }

    init(draft: IncidentDraft) {
        self.draft = draft
        self.isQuickLookFallback = ErrorFeedback.isQuickLookProcess
        // Q30-17: Never mutate `draft.includeDocument` / `draft.shareAttachment` when opening the
        // Quick Look fallback window — keep attachment controls hidden locally while preserving the
        // cached draft's captured document selection for any later explicit host review!
        self.displayedMaterialRevision = draft.materialRevision
        self.displayedTextEditRevision = draft.textEditRevision
        self.displayedDiagnosticsEditRevision = draft.diagnosticsEditRevision
        self.displayedIncludeDiagnostics = draft.includeDiagnostics
        self.lastObservedRevocationGeneration = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: draft.incident.id)
        draft.prepareDefaultContent()
        let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let geometry = Self.fittedWindowGeometry(forVisibleFrame: visibleFrame)
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: geometry.initialSize), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init(window: window); window.delegate = self; window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false; window.isFloatingPanel = false
        window.title = ErrorFeedback.text("Report This Problem"); window.minSize = geometry.minSize
        window.contentView = FeedbackCanvasView(frame: NSRect(origin: .zero, size: geometry.initialSize))
        collapsedPreferredHeight = geometry.initialSize.height
        // Bind default feedback submission back to this live window via `onDeliveryFailureHandled`
        // so Quick Look fallback submissions surface outcomes directly here AND, if this window is
        // closed and replaced before a delayed browser launch fails, the failure routes to the
        // live replacement window instead of being dropped silently (Q21-07, H30-09).
        self.openFeedback = { [weak self] submittedDraft in
            ErrorFeedback.report(submittedDraft, onDeliveryFailureHandled: { [weak self] failedDraft, unconfirmed in
                guard let self, !self.isClosed, self.draft.incident.id == failedDraft.incident.id else { return false }
                self.updateStatus(failed: true, unconfirmed: unconfirmed)
                return true
            })
        }

        // MARK: Top Header Banner
        let headerSurface = FeedbackSurfaceCard(variant: .headerWash, cornerRadius: 0)
        headerSurface.translatesAutoresizingMaskIntoConstraints = false
        let badgeMeta = FeedbackPanelStyle.badgeStyle(for: draft.incident.kind)
        let iconBadge = FeedbackIconBadge(symbolName: badgeMeta.symbol, fallbacks: badgeMeta.fallbacks, tint: badgeMeta.color, size: 38)
        let heading = NSTextField(wrappingLabelWithString: ErrorFeedback.text(draft.incident.displayTitle))
        heading.font = .systemFont(ofSize: 15.5, weight: .semibold)
        heading.textColor = .labelColor
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let guidance = NSTextField(wrappingLabelWithString: ErrorFeedback.text(draft.incident.guidance))
        guidance.font = .systemFont(ofSize: 12.5, weight: .regular)
        guidance.textColor = .secondaryLabelColor
        guidance.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let headerTextStack = NSStackView(views: [heading, guidance])
        headerTextStack.orientation = .vertical
        headerTextStack.alignment = .leading
        headerTextStack.spacing = 3
        headerTextStack.translatesAutoresizingMaskIntoConstraints = false
        let headerRow = NSStackView(views: [iconBadge, headerTextStack])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 14
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerSurface.addSubview(headerRow)
        let headerSeparator = FeedbackPanelStyle.makeHairlineSeparator()

        // MARK: Scrollable Form Body
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = FeedbackPanelStyle.sectionSpacing
        content.translatesAutoresizingMaskIntoConstraints = false

        // Section 1: Feedback Description
        let notesSection = NSStackView()
        notesSection.orientation = .vertical
        notesSection.alignment = .leading
        notesSection.spacing = 7
        notesSection.translatesAutoresizingMaskIntoConstraints = false
        let notesLabel = FeedbackPanelStyle.makeSectionTitle(ErrorFeedback.text("Feedback description"))
        restoreArchivedNotesButton.title = ErrorFeedback.text("Restore Previous Draft Notes")
        FeedbackPanelStyle.styleSecondaryButton(restoreArchivedNotesButton, symbolName: "arrow.uturn.backward")
        restoreArchivedNotesButton.controlSize = .small
        restoreArchivedNotesButton.target = self
        restoreArchivedNotesButton.action = #selector(restoreArchivedNotes)
        restoreArchivedNotesButton.isHidden = draft.archivedUnrelatedJobNotes.isEmpty
        let notesHeaderSpacer = NSView()
        notesHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let notesHeaderRow = NSStackView(views: [notesLabel, notesHeaderSpacer, restoreArchivedNotesButton])
        notesHeaderRow.orientation = .horizontal
        notesHeaderRow.alignment = .centerY
        notesHeaderRow.spacing = 8
        notesHeaderRow.translatesAutoresizingMaskIntoConstraints = false
        notesSection.addArrangedSubview(notesHeaderRow)

        let notesBox = FeedbackTextEditorBox(
            textView: notes,
            minHeight: 112,
            preferredHeight: 124,
            font: .systemFont(ofSize: 12.5, weight: .regular),
            lineSpacing: 3,
            editable: true
        )
        notes.string = draft.notes
        notes.delegate = self
        notes.setAccessibilityLabel(ErrorFeedback.text("Feedback description"))
        notesSection.addArrangedSubview(notesBox)
        content.addArrangedSubview(notesSection)

        // Section 2: Document Attachment & Privacy Card
        let attachmentCard = FeedbackSurfaceCard(variant: .card)
        attachmentCard.translatesAutoresizingMaskIntoConstraints = false
        let attachmentStack = NSStackView()
        attachmentStack.orientation = .vertical
        attachmentStack.alignment = .leading
        attachmentStack.spacing = 10
        attachmentStack.translatesAutoresizingMaskIntoConstraints = false

        includeFile.font = .systemFont(ofSize: 13, weight: .medium)
        syncIncludeDocumentTitle()
        includeFile.target = self; includeFile.action = #selector(toggleDocument(_:)); includeFile.state = draft.includeDocument ? .on : .off
        shareFile.font = .systemFont(ofSize: 12.5, weight: .regular)
        shareFile.target = self; shareFile.action = #selector(toggleSharing(_:)); shareFile.state = draft.shareAttachment ? .on : .off; shareFile.isEnabled = draft.includeDocument
        let shareIndentContainer = NSView()
        shareIndentContainer.translatesAutoresizingMaskIntoConstraints = false
        shareFile.translatesAutoresizingMaskIntoConstraints = false
        shareIndentContainer.addSubview(shareFile)
        NSLayoutConstraint.activate([
            shareFile.leadingAnchor.constraint(equalTo: shareIndentContainer.leadingAnchor, constant: 20),
            shareFile.trailingAnchor.constraint(lessThanOrEqualTo: shareIndentContainer.trailingAnchor),
            shareFile.topAnchor.constraint(equalTo: shareIndentContainer.topAnchor),
            shareFile.bottomAnchor.constraint(equalTo: shareIndentContainer.bottomAnchor),
        ])
        let toggleGroup = NSStackView(views: [includeFile, shareIndentContainer])
        toggleGroup.orientation = .vertical
        toggleGroup.alignment = .leading
        toggleGroup.spacing = 6
        toggleGroup.translatesAutoresizingMaskIntoConstraints = false
        attachmentStack.addArrangedSubview(toggleGroup)

        let attachmentDivider = FeedbackPanelStyle.makeHairlineSeparator()
        attachmentStack.addArrangedSubview(attachmentDivider)

        attachmentIconView.translatesAutoresizingMaskIntoConstraints = false
        attachmentIconView.imageScaling = .scaleProportionallyDown
        attachmentIconView.setContentHuggingPriority(.required, for: .horizontal)
        attachmentIconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        attachmentInfo.font = .systemFont(ofSize: 12, weight: .regular)
        attachmentInfo.textColor = .secondaryLabelColor
        attachmentInfo.isSelectable = true
        attachmentInfo.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let attachmentStatusRow = NSStackView(views: [attachmentIconView, attachmentInfo])
        attachmentStatusRow.orientation = .horizontal
        attachmentStatusRow.alignment = .top
        attachmentStatusRow.spacing = 7
        attachmentStatusRow.translatesAutoresizingMaskIntoConstraints = false
        attachmentStack.addArrangedSubview(attachmentStatusRow)

        let attachmentActions = NSStackView()
        attachmentActions.orientation = .horizontal
        attachmentActions.alignment = .centerY
        attachmentActions.spacing = 8
        FeedbackPanelStyle.styleSecondaryButton(revealFile, symbolName: "eye")
        revealFile.target = self; revealFile.action = #selector(reviewAttachment); revealFile.isEnabled = false
        attachmentActions.addArrangedSubview(revealFile)
        FeedbackPanelStyle.styleSecondaryButton(chooseFileButton, symbolName: "doc.badge.plus", fallbacks: ["folder"])
        chooseFileButton.target = self; chooseFileButton.action = #selector(chooseDocument)
        attachmentActions.addArrangedSubview(chooseFileButton)
        attachmentStack.addArrangedSubview(attachmentActions)

        deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment")
        FeedbackPanelStyle.styleSecondaryButton(deleteAttachment, symbolName: "trash", destructive: true)
        deleteAttachment.target = self; deleteAttachment.action = #selector(revokeAttachment)
        if let existingKey = draft.preparedAttachmentJobKey {
            displayedDeleteJobState = .keyed(existingKey)
            deleteAttachment.isHidden = false
        } else {
            displayedDeleteJobState = .none
            deleteAttachment.isHidden = true
        }
        attachmentStack.addArrangedSubview(deleteAttachment)

        manageAttachmentsButton.title = ErrorFeedback.text("Open My Feedback")
        FeedbackPanelStyle.styleSecondaryButton(manageAttachmentsButton, symbolName: "tray.full", fallbacks: ["folder"])
        manageAttachmentsButton.target = self
        manageAttachmentsButton.action = #selector(openAttachmentManager)
        manageAttachmentsButton.isHidden = true
        attachmentStack.addArrangedSubview(manageAttachmentsButton)

        let privacyIcon = NSImageView()
        privacyIcon.translatesAutoresizingMaskIntoConstraints = false
        privacyIcon.image = FeedbackPanelStyle.symbol("lock.shield", fallbacks: ["lock"], pointSize: 11.5, weight: .medium)
        privacyIcon.contentTintColor = .tertiaryLabelColor
        privacyIcon.setContentHuggingPriority(.required, for: .horizontal)
        let sharing = NSTextField(wrappingLabelWithString: ErrorFeedback.text("Attachments go to FluxMarkdown (t.xykong.cc), privately by default. Maintainers retrieve private files through audited access, and host administrators have storage access; GitHub shows a reference only. Enable public sharing to publish a download link. Unlinked files expire in 7 days; private files within 30 days. You can delete uploaded files here."))
        sharing.font = .systemFont(ofSize: 11, weight: .regular)
        sharing.textColor = .secondaryLabelColor
        sharing.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let privacyRow = NSStackView(views: [privacyIcon, sharing])
        privacyRow.orientation = .horizontal
        privacyRow.alignment = .top
        privacyRow.spacing = 6
        privacyRow.translatesAutoresizingMaskIntoConstraints = false
        attachmentStack.addArrangedSubview(privacyRow)

        attachmentCard.addSubview(attachmentStack)
        // Quick Look's fallback report transport (`directGitHub`) cannot upload attachments or carry
        // attachment receipts; keep attachment workflows strictly in the host app (Q22-40).
        if isQuickLookFallback {
            includeFile.state = .off
            includeFile.isEnabled = false
            shareFile.state = .off
            shareFile.isEnabled = false
            revealFile.isEnabled = false
            chooseFileButton.isEnabled = false
            deleteAttachment.isHidden = true
            attachmentCard.isHidden = true
        }
        content.addArrangedSubview(attachmentCard)

        // Section 3: Collapsible Diagnostic Report Card
        let diagnosticsCard = FeedbackSurfaceCard(variant: .card)
        diagnosticsCard.translatesAutoresizingMaskIntoConstraints = false
        let diagnosticsStack = NSStackView()
        diagnosticsStack.orientation = .vertical
        diagnosticsStack.alignment = .leading
        diagnosticsStack.spacing = 0
        diagnosticsStack.translatesAutoresizingMaskIntoConstraints = false

        disclosure.title = "▸ " + ErrorFeedback.text("Diagnostic report")
        disclosure.font = .systemFont(ofSize: 12.5, weight: .semibold)
        disclosure.contentTintColor = .labelColor
        disclosure.target = self; disclosure.action = #selector(toggleTechnical(_:))
        disclosure.setButtonType(.pushOnPushOff)
        disclosure.isBordered = false
        disclosure.alignment = .left
        disclosure.setAccessibilityValue(ErrorFeedback.text("collapsed"))

        diagnosticsIndicator.translatesAutoresizingMaskIntoConstraints = false
        diagnosticsIndicator.imageScaling = .scaleProportionallyDown
        diagnosticsIndicator.setContentHuggingPriority(.required, for: .horizontal)
        let disclosureSpacer = NSView()
        disclosureSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let disclosureRow = NSStackView(views: [disclosure, disclosureSpacer, diagnosticsIndicator])
        disclosureRow.orientation = .horizontal
        disclosureRow.alignment = .centerY
        disclosureRow.spacing = 8
        disclosureRow.translatesAutoresizingMaskIntoConstraints = false
        disclosureRow.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        let disclosureHeaderTap = FeedbackDisclosureHeaderContainer()
        disclosureHeaderTap.targetButton = disclosure
        disclosureHeaderTap.translatesAutoresizingMaskIntoConstraints = false
        disclosureHeaderTap.addSubview(disclosureRow)
        NSLayoutConstraint.activate([
            disclosureRow.leadingAnchor.constraint(equalTo: disclosureHeaderTap.leadingAnchor),
            disclosureRow.trailingAnchor.constraint(equalTo: disclosureHeaderTap.trailingAnchor),
            disclosureRow.topAnchor.constraint(equalTo: disclosureHeaderTap.topAnchor),
            disclosureRow.bottomAnchor.constraint(equalTo: disclosureHeaderTap.bottomAnchor),
        ])
        diagnosticsStack.addArrangedSubview(disclosureHeaderTap)

        technical.orientation = .vertical
        technical.alignment = .leading
        technical.spacing = 10
        technical.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 12, right: 14)
        technical.translatesAutoresizingMaskIntoConstraints = false
        let diagDivider = FeedbackPanelStyle.makeHairlineSeparator()
        technical.addArrangedSubview(diagDivider)
        includeDiagnosticsCheckbox.font = .systemFont(ofSize: 12.5, weight: .regular)
        includeDiagnosticsCheckbox.target = self; includeDiagnosticsCheckbox.action = #selector(toggle(_:)); includeDiagnosticsCheckbox.state = draft.includeDiagnostics ? .on : .off
        technical.addArrangedSubview(includeDiagnosticsCheckbox)
        let detailsBox = FeedbackTextEditorBox(
            textView: details,
            minHeight: 168,
            preferredHeight: 184,
            font: .monospacedSystemFont(ofSize: 11, weight: .regular),
            lineSpacing: 2.5,
            editable: false
        )
        details.string = draft.diagnosticsText
        technical.addArrangedSubview(detailsBox)
        technical.isHidden = true
        diagnosticsStack.addArrangedSubview(technical)
        diagnosticsCard.addSubview(diagnosticsStack)
        content.addArrangedSubview(diagnosticsCard)

        // Section 4: Semantic Status Banner + Embedded Fallback Actions
        failureActions.orientation = .horizontal
        failureActions.alignment = .centerY
        failureActions.spacing = 8
        hostHandoffRetryButton.target = self
        hostHandoffRetryButton.action = #selector(retryHostHandoffAction)
        FeedbackPanelStyle.styleSecondaryButton(hostHandoffRetryButton, symbolName: "arrow.clockwise")
        hostHandoffRetryButton.isHidden = true
        failureActions.addArrangedSubview(hostHandoffRetryButton)
        let copyBtn = NSButton(title: ErrorFeedback.text("Copy Report"), target: self, action: #selector(copyReport))
        FeedbackPanelStyle.styleSecondaryButton(copyBtn, symbolName: "doc.on.doc")
        failureActions.addArrangedSubview(copyBtn)
        // Sandboxed Quick Look holds read-only user-selected file access and cannot write arbitrary
        // user folders via NSSavePanel; hide Save Report in Quick Look fallback mode (Q23-16).
        let saveBtn = NSButton(title: ErrorFeedback.text("Save Report…"), target: self, action: #selector(saveReport))
        FeedbackPanelStyle.styleSecondaryButton(saveBtn, symbolName: "square.and.arrow.down", fallbacks: ["arrow.down.doc"])
        saveBtn.isHidden = isQuickLookFallback
        saveReportButton = saveBtn
        failureActions.addArrangedSubview(saveBtn)
        failureActions.isHidden = true
        let banner = FeedbackStatusBanner(statusLabel: status, actionsView: failureActions)
        statusBanner = banner
        content.addArrangedSubview(banner)

        // Selectable full-report fallback box shown only when Copy Report fails so the user can
        // select the exact attempted `finalReportText` (including notes & diagnostics choice) (Q25-07).
        let copyFallbackBox = FeedbackTextEditorBox(
            textView: manualCopyText,
            minHeight: 112,
            preferredHeight: 132,
            font: .monospacedSystemFont(ofSize: 11, weight: .regular),
            lineSpacing: 2.5,
            editable: false
        )
        manualCopyText.isSelectable = true
        manualCopyText.setAccessibilityLabel(ErrorFeedback.text("Copy Report"))
        copyFallbackBox.isHidden = true
        manualCopyBox = copyFallbackBox
        content.addArrangedSubview(copyFallbackBox)

        status.onStringValueChanged = { [weak self] text in
            self?.syncStatusBannerAppearance(for: text)
        }
        attachmentInfo.onStringValueChanged = { [weak self] text in
            self?.syncAttachmentStatusIcon(for: text)
        }

        // MARK: Pinned Bottom Footer Bar
        let footerSeparator = FeedbackPanelStyle.makeHairlineSeparator()
        let footerSurface = FeedbackSurfaceCard(variant: .footerBar, cornerRadius: 0)
        footerSurface.translatesAutoresizingMaskIntoConstraints = false
        let actions = NSStackView()
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 10
        actions.translatesAutoresizingMaskIntoConstraints = false
        let cancel = NSButton(title: ErrorFeedback.text("Cancel"), target: self, action: #selector(dismiss))
        FeedbackPanelStyle.styleSecondaryButton(cancel)
        cancel.keyEquivalent = "\u{1b}"
        submit.title = ErrorFeedback.text((!isQuickLookFallback && draft.includeDocument) ? "Upload Attachment and Continue…" : "Continue Without Attachment…")
        FeedbackPanelStyle.stylePrimaryButton(submit)
        submit.target = self; submit.action = #selector(openPage); submit.keyEquivalent = "\r"
        actions.addArrangedSubview(cancel)
        actions.addArrangedSubview(submit)
        footerSurface.addSubview(actions)

        // Place scrollable form body inside an outer NSScrollView between pinned header and pinned footer so
        // compact 640pt screens keep Cancel and Continue reachable even when Diagnostics expands (H10-53).
        if let rootView = window.contentView {
            // Q29-03: Use cached in-memory UI language so fallback report window creation never
            // performs synchronous disk `stat`/reads on a stalled home volume.
            rootView.userInterfaceLayoutDirection = FeedbackPanelStyle.layoutDirection(for: ErrorFeedback.preferenceProvider().cachedUILanguage)
            let outerScroll = NSScrollView()
            outerScroll.hasVerticalScroller = true
            outerScroll.hasHorizontalScroller = false
            outerScroll.autohidesScrollers = true
            outerScroll.scrollerStyle = .overlay
            outerScroll.drawsBackground = false
            outerScroll.borderType = .noBorder
            outerScroll.translatesAutoresizingMaskIntoConstraints = false
            let documentContainer = FlippedPanelDocumentView()
            documentContainer.translatesAutoresizingMaskIntoConstraints = false
            outerScroll.documentView = documentContainer
            documentContainer.addSubview(content)

            rootView.addSubview(headerSurface)
            rootView.addSubview(headerSeparator)
            rootView.addSubview(outerScroll)
            rootView.addSubview(footerSeparator)
            rootView.addSubview(footerSurface)

            let pad = FeedbackPanelStyle.windowHorizontalPadding
            NSLayoutConstraint.activate([
                headerSurface.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                headerSurface.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                headerSurface.topAnchor.constraint(equalTo: rootView.topAnchor),
                headerRow.leadingAnchor.constraint(equalTo: headerSurface.leadingAnchor, constant: pad),
                headerRow.trailingAnchor.constraint(equalTo: headerSurface.trailingAnchor, constant: -pad),
                headerRow.topAnchor.constraint(equalTo: headerSurface.topAnchor, constant: 16),
                headerRow.bottomAnchor.constraint(equalTo: headerSurface.bottomAnchor, constant: -14),
                heading.widthAnchor.constraint(equalTo: headerTextStack.widthAnchor),
                guidance.widthAnchor.constraint(equalTo: headerTextStack.widthAnchor),

                headerSeparator.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                headerSeparator.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                headerSeparator.topAnchor.constraint(equalTo: headerSurface.bottomAnchor),

                outerScroll.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                outerScroll.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                outerScroll.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor),
                outerScroll.bottomAnchor.constraint(equalTo: footerSeparator.topAnchor),
                documentContainer.widthAnchor.constraint(equalTo: outerScroll.contentView.widthAnchor),

                content.leadingAnchor.constraint(equalTo: documentContainer.leadingAnchor, constant: pad),
                content.trailingAnchor.constraint(equalTo: documentContainer.trailingAnchor, constant: -pad),
                content.topAnchor.constraint(equalTo: documentContainer.topAnchor, constant: 16),
                content.bottomAnchor.constraint(equalTo: documentContainer.bottomAnchor, constant: -16),

                notesSection.widthAnchor.constraint(equalTo: content.widthAnchor),
                notesHeaderRow.widthAnchor.constraint(equalTo: notesSection.widthAnchor),
                notesBox.widthAnchor.constraint(equalTo: notesSection.widthAnchor),

                attachmentCard.widthAnchor.constraint(equalTo: content.widthAnchor),
                attachmentStack.leadingAnchor.constraint(equalTo: attachmentCard.leadingAnchor, constant: 14),
                attachmentStack.trailingAnchor.constraint(equalTo: attachmentCard.trailingAnchor, constant: -14),
                attachmentStack.topAnchor.constraint(equalTo: attachmentCard.topAnchor, constant: 12),
                attachmentStack.bottomAnchor.constraint(equalTo: attachmentCard.bottomAnchor, constant: -12),
                toggleGroup.widthAnchor.constraint(equalTo: attachmentStack.widthAnchor),
                shareIndentContainer.widthAnchor.constraint(equalTo: toggleGroup.widthAnchor),
                attachmentDivider.widthAnchor.constraint(equalTo: attachmentStack.widthAnchor),
                attachmentStatusRow.widthAnchor.constraint(equalTo: attachmentStack.widthAnchor),
                attachmentIconView.widthAnchor.constraint(equalToConstant: 14),
                attachmentIconView.heightAnchor.constraint(equalToConstant: 14),
                privacyRow.widthAnchor.constraint(equalTo: attachmentStack.widthAnchor),
                privacyIcon.widthAnchor.constraint(equalToConstant: 13),
                privacyIcon.heightAnchor.constraint(equalToConstant: 13),

                diagnosticsCard.widthAnchor.constraint(equalTo: content.widthAnchor),
                diagnosticsStack.leadingAnchor.constraint(equalTo: diagnosticsCard.leadingAnchor),
                diagnosticsStack.trailingAnchor.constraint(equalTo: diagnosticsCard.trailingAnchor),
                diagnosticsStack.topAnchor.constraint(equalTo: diagnosticsCard.topAnchor),
                diagnosticsStack.bottomAnchor.constraint(equalTo: diagnosticsCard.bottomAnchor),
                disclosureHeaderTap.widthAnchor.constraint(equalTo: diagnosticsStack.widthAnchor),
                diagnosticsIndicator.widthAnchor.constraint(equalToConstant: 14),
                diagnosticsIndicator.heightAnchor.constraint(equalToConstant: 14),
                technical.widthAnchor.constraint(equalTo: diagnosticsStack.widthAnchor),
                diagDivider.widthAnchor.constraint(equalTo: technical.widthAnchor, constant: -28),
                detailsBox.widthAnchor.constraint(equalTo: technical.widthAnchor, constant: -28),

                banner.widthAnchor.constraint(equalTo: content.widthAnchor),
                copyFallbackBox.widthAnchor.constraint(equalTo: content.widthAnchor),

                footerSeparator.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                footerSeparator.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                footerSeparator.bottomAnchor.constraint(equalTo: footerSurface.topAnchor),

                footerSurface.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                footerSurface.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                footerSurface.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
                actions.trailingAnchor.constraint(equalTo: footerSurface.trailingAnchor, constant: -pad),
                actions.leadingAnchor.constraint(greaterThanOrEqualTo: footerSurface.leadingAnchor, constant: pad),
                actions.topAnchor.constraint(equalTo: footerSurface.topAnchor, constant: 12),
                actions.bottomAnchor.constraint(equalTo: footerSurface.bottomAnchor, constant: -14),
            ])
        }
        syncDiagnosticsIndicator()
        window.initialFirstResponder = notes
        jobsObserver = NotificationCenter.default.addObserver(
            forName: FeedbackAttachmentJob.jobsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self, !self.isClosed else { return }
            if let changedID = notification.userInfo?["incidentID"] as? UUID,
               changedID != self.draft.incident.id {
                return
            }
            let currentRevGen = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: self.draft.incident.id)
            if currentRevGen != self.lastObservedRevocationGeneration {
                self.lastObservedRevocationGeneration = currentRevGen
                self.invalidateInFlightAttachmentWork()
            }
            self.scheduleMetadataRefresh(forceRebindDeleteTarget: false)
        }
        scheduleMetadataRefresh(forceRebindDeleteTarget: true)
        updateSubmitAvailability()
        prepareAttachment()
        updateStatus(failed: false)
        fitWindowHeightToContent(animated: false, visibleFrame: visibleFrame)
        window.center()
    }
    deinit {
        if let jobsObserver {
            NotificationCenter.default.removeObserver(jobsObserver)
        }
    }
    required init?(coder: NSCoder) { nil }

    /// Synchronizes the entire review panel when a new material revision or reopened draft arrives.
    func refreshFromDraft(
        invalidateConsent: Bool,
        failed: Bool?,
        unconfirmed: Bool = false,
        hostHandoffFailure: ErrorFeedback.QuickLookHostHandoffFailure? = nil,
        trackingPending: Bool? = nil,
        payloadLimitError: (transport: ErrorFeedback.QuickLookFeedbackTransport, violation: ErrorFeedback.QuickLookPayloadLimitViolation)? = nil,
        deliveryTransport: ErrorFeedback.QuickLookFeedbackTransport? = nil
    ) {
        if uploadTask != nil {
            // Queue the handoff while upload/delete is busy and apply atomically when the task completes (H08).
            let existing = pendingRefreshState
            let mergedFailed: Bool? = {
                if let failed {
                    return (existing?.failed ?? false) || failed
                }
                return existing?.failed
            }()
            pendingRefreshState = (
                invalidateConsent: (existing?.invalidateConsent ?? false) || invalidateConsent,
                failed: mergedFailed,
                unconfirmed: (existing?.unconfirmed ?? false) || unconfirmed,
                trackingPending: trackingPending ?? existing?.trackingPending
            )
            if let hostHandoffFailure {
                self.hostHandoffFailure = hostHandoffFailure
            }
            return
        }
        displayedMaterialRevision = draft.materialRevision
        displayedTextEditRevision = draft.textEditRevision
        displayedDiagnosticsEditRevision = draft.diagnosticsEditRevision
        displayedIncludeDiagnostics = draft.includeDiagnostics
        // Populate displayed notes and diagnostic toggles BEFORE `updateStatus` so prefill
        // truncation detection inspects the new draft text rather than stale editor text (Q13-22).
        notes.string = draft.notes
        details.string = draft.diagnosticsText
        syncManualCopyFallbackIfVisible()
        restoreArchivedNotesButton.isHidden = draft.archivedUnrelatedJobNotes.isEmpty
        syncIncludeDocumentTitle()
        includeFile.state = (!isQuickLookFallback && draft.includeDocument) ? .on : .off
        includeDiagnosticsCheckbox.state = draft.includeDiagnostics ? .on : .off
        syncDiagnosticsIndicator()
        shareFile.state = (!isQuickLookFallback && draft.shareAttachment) ? .on : .off
        shareFile.isEnabled = !isQuickLookFallback && draft.includeDocument
        updateStatus(
            failed: failed,
            unconfirmed: unconfirmed,
            hostHandoffFailure: hostHandoffFailure,
            trackingPending: trackingPending,
            deliveryTransport: deliveryTransport
        )
        if let payloadLimitError {
            presentQuickLookPayloadSizeError(
                for: payloadLimitError.transport,
                violation: payloadLimitError.violation
            )
        }
        scheduleMetadataRefresh(forceRebindDeleteTarget: true)
        submit.title = ErrorFeedback.text((!isQuickLookFallback && draft.includeDocument) ? "Upload Attachment and Continue…" : "Continue Without Attachment…")
        if invalidateConsent {
            // Retire any in-flight file-picker read and restore controls when a newer material revision arrives (Q9-03).
            activeDocumentReplaceTimeoutWorkItem?.cancel()
            activeDocumentReplaceTimeoutWorkItem = nil
            activeDocumentReplaceToken = nil
            pendingConsent = nil
            reviewedPackage = nil
            reviewedResourceDigests = nil
            cancelActivePrepare()
            cancelActiveVerify()
            includeFile.isEnabled = !isQuickLookFallback
            shareFile.isEnabled = !isQuickLookFallback && draft.includeDocument
            revealFile.isEnabled = false
            updateSubmitAvailability()
            prepareAttachment()
        } else {
            updateSubmitAvailability()
        }
    }

    private func invalidateInFlightAttachmentWork() {
        pendingConsent = nil
        reviewedPackage = nil
        reviewedResourceDigests = nil
        cancelActivePrepare()
        cancelActiveVerify()
        draft.attachmentURL = nil
        draft.attachmentFingerprint = nil
        draft.attachmentZipSHA256 = nil
        draft.preparedAttachmentJobKey = nil
        draft.clearUploadedReceipt()
        syncManualCopyFallbackIfVisible()
        draft.restoredUpload = false
        revealFile.isEnabled = false
    }

    private var hasSyncedDisplayedNotes: Bool {
        uploadTask == nil
            && displayedMaterialRevision == draft.materialRevision
            && displayedTextEditRevision == draft.textEditRevision
    }

    private var hasUnsyncedDisplayedControls: Bool {
        displayedMaterialRevision != draft.materialRevision
            || displayedTextEditRevision != draft.textEditRevision
            || displayedDiagnosticsEditRevision != draft.diagnosticsEditRevision
            || displayedIncludeDiagnostics != draft.includeDiagnostics
            || (includeDiagnosticsCheckbox.state == .on) != draft.includeDiagnostics
    }

    private func applyQueuedRefreshIfNeeded() {
        let revisionDrifted = hasUnsyncedDisplayedControls
        if let pending = pendingRefreshState {
            pendingRefreshState = nil
            refreshFromDraft(
                invalidateConsent: pending.invalidateConsent || revisionDrifted,
                failed: pending.failed,
                unconfirmed: pending.unconfirmed,
                trackingPending: pending.trackingPending
            )
        } else if revisionDrifted {
            refreshFromDraft(invalidateConsent: true, failed: nil)
        }
    }

    /// Restores or copies unsent notes archived when switching to a replacement attachment job (H10-43, Q13-04, Q13-22).
    @objc private func restoreArchivedNotes() {
        let sortedKeys = draft.archivedUnrelatedJobNotes.keys.sorted()
        guard !sortedKeys.isEmpty else {
            restoreArchivedNotesButton.isHidden = true
            return
        }
        // Round-robin across all archived buckets so multiple preserved drafts remain reachable (H10-43).
        let bucket: String
        if let last = lastRestoredArchivedBucket, let next = sortedKeys.first(where: { $0 > last }) {
            bucket = next
        } else {
            bucket = sortedKeys[0]
        }
        guard let archivedText = draft.archivedUnrelatedJobNotes.removeValue(forKey: bucket) else { return }
        lastRestoredArchivedBucket = bucket
        let currentNotes = notes.string
        // Keep the identity of the currently displayed notes separate from `preparedAttachmentJobKey`
        // so cycling across 3+ archived drafts rotates each displaced text into its own vacated slot
        // without ever overwriting an unsent draft (Q13-04).
        let baseSaveBucket = draft.displayedNotesBucketKey ?? draft.preparedAttachmentJobKey ?? "current"
        if !currentNotes.isEmpty && currentNotes != archivedText {
            var saveBucket = baseSaveBucket
            if saveBucket == bucket || (draft.archivedUnrelatedJobNotes[saveBucket] != nil && draft.archivedUnrelatedJobNotes[saveBucket] != currentNotes) {
                var suffix = 2
                while draft.archivedUnrelatedJobNotes["\(baseSaveBucket)#\(suffix)"] != nil || "\(baseSaveBucket)#\(suffix)" == bucket {
                    suffix += 1
                }
                saveBucket = "\(baseSaveBucket)#\(suffix)"
            }
            draft.archivedUnrelatedJobNotes[saveBucket] = currentNotes
        }
        draft.displayedNotesBucketKey = bucket
        notes.string = archivedText
        draft.notes = archivedText
        draft.textEditRevision = ErrorFeedback.nextEditRevision(for: draft.incident.id)
        pendingConsent = nil
        if draft.includeDiagnostics {
            cancelActivePrepare()
            cancelActiveVerify()
            reviewedPackage = nil
            draft.attachmentURL = nil
            draft.attachmentFingerprint = nil
            draft.attachmentZipSHA256 = nil
            draft.attachmentZipVerified = false
            draft.clearUploadedReceipt()
            revealFile.isEnabled = false
        }
        restoreArchivedNotesButton.isHidden = draft.archivedUnrelatedJobNotes.isEmpty

        // Recompute prefill truncation and Copy/Save action visibility for the restored notes while
        // preserving confirmation that previous notes were restored (Q13-22).
        let wasHidden = failureActions.isHidden
        let truncated = isPrefilledFeedbackURLTruncated()
        failureActions.isHidden = !(browserLaunchFailed || truncated)
        let restoredConfirmation = ErrorFeedback.text("Restored previous draft notes.")
        if browserLaunchFailed {
            status.stringValue = restoredConfirmation + " " + ErrorFeedback.text(
                IncidentNotice.fallbackStatusKey(
                    transport: browserLaunchDeliveryTransport,
                    unconfirmed: browserLaunchUnconfirmed,
                    isQuickLookFallback: isQuickLookFallback
                )
            )
        } else if truncated {
            status.stringValue = restoredConfirmation + " " + ErrorFeedback.text(
                isQuickLookFallback
                    ? "GitHub prefill is shortened for URL limits. Use Copy Report to include the full text."
                    : "GitHub prefill is shortened for URL limits. Use Copy Report or Save Report to include the full text."
            )
        } else {
            status.stringValue = restoredConfirmation
        }
        syncManualCopyFallbackIfVisible()
        syncStatusBannerAppearance(for: status.stringValue)
        if wasHidden != failureActions.isHidden {
            fitWindowHeightToContent(animated: false)
        }
        if !isQuickLookFallback && draft.includeDiagnostics && draft.includeDocument {
            updateSubmitAvailability()
            prepareAttachment(consent: nil, deferIfSlotBusy: true)
        }
    }

    private func currentMetadataInspector() -> (UUID) -> FeedbackAttachmentMetadataInspection {
        metadataInspectorForTesting ?? Self.defaultMetadataInspectorForTesting ?? FeedbackAttachmentJob.inspectMetadata
    }

    /// Inspects persisted attachment metadata off the main thread under a bounded deadline and
    /// bounded physical concurrency, coalescing concurrent notifications and ignoring late stale
    /// results so a stalled journal read can never lock the editor or other windows (Q11-15, Q22-43).
    private func scheduleMetadataRefresh(
        forceRebindDeleteTarget: Bool = false,
        completion: ((FeedbackAttachmentMetadataInspection) -> Void)? = nil
    ) {
        guard !isClosed, !isQuickLookFallback else {
            completion?(.absent)
            return
        }
        if metadataRefreshInFlight {
            metadataRefreshQueued = true
            if forceRebindDeleteTarget {
                metadataRefreshQueuedForceRebind = true
            }
            if let completion {
                queuedMetadataRefreshCompletions.append(completion)
            }
            return
        }
        metadataRefreshInFlight = true
        metadataRefreshGeneration &+= 1
        let capturedRefreshGen = metadataRefreshGeneration
        let incidentID = draft.incident.id
        if let completion {
            activeMetadataRefreshCompletions.append(completion)
        }
        let inspector = currentMetadataInspector()
        let threadHook = Self.onMetadataInspectThreadForTesting
        let timeout = max(0.05, metadataInspectionTimeoutForTesting ?? Self.defaultMetadataInspectionTimeoutForTesting ?? defaultMetadataInspectionTimeout)
        let settleLock = NSLock()
        var settled = false
        var timeoutItem: DispatchWorkItem?

        let finishRefresh: (FeedbackAttachmentMetadataInspection) -> Void = { [weak self] inspection in
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let pendingTimeout = timeoutItem
            timeoutItem = nil
            settleLock.unlock()
            pendingTimeout?.cancel()

            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    completion?(inspection)
                    return
                }
                guard self.metadataRefreshGeneration == capturedRefreshGen else { return }
                self.metadataRefreshInFlight = false
                let callbacks = self.activeMetadataRefreshCompletions
                self.activeMetadataRefreshCompletions.removeAll()
                let shouldRunAgain = self.metadataRefreshQueued
                let queuedForceRebind = self.metadataRefreshQueuedForceRebind
                let queuedCallbacks = self.queuedMetadataRefreshCompletions
                self.metadataRefreshQueued = false
                self.metadataRefreshQueuedForceRebind = false
                self.queuedMetadataRefreshCompletions.removeAll()

                if !self.isClosed && self.draft.incident.id == incidentID {
                    self.cachedMetadataInspection = inspection
                    self.applyDeleteJobBinding(from: inspection, forceRebind: forceRebindDeleteTarget)
                    self.updateSubmitAvailability()
                }
                for cb in callbacks { cb(inspection) }
                if shouldRunAgain && !self.isClosed {
                    self.scheduleMetadataRefresh(forceRebindDeleteTarget: queuedForceRebind) { fresh in
                        for cb in queuedCallbacks { cb(fresh) }
                    }
                } else {
                    for cb in queuedCallbacks { cb(inspection) }
                }
            }
        }

        let workItem = DispatchWorkItem {
            finishRefresh(.transientIOError(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
        }
        settleLock.lock()
        timeoutItem = workItem
        settleLock.unlock()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: workItem)
        Self.attachmentIOQueue.async {
            let acquired = Self.attachmentInspectionGate.wait(timeout: .now() + timeout) == .success
            guard acquired else {
                finishRefresh(.transientIOError(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                return
            }
            defer { Self.attachmentInspectionGate.signal() }
            threadHook?(Thread.isMainThread)
            let inspection = inspector(incidentID)
            finishRefresh(inspection)
        }
    }

    private func inspectMetadataOffMain(_ incidentID: UUID) async -> FeedbackAttachmentMetadataInspection {
        if isQuickLookFallback { return .absent }
        let inspector = currentMetadataInspector()
        let threadHook = Self.onMetadataInspectThreadForTesting
        let timeout = max(0.05, metadataInspectionTimeoutForTesting ?? Self.defaultMetadataInspectionTimeoutForTesting ?? defaultMetadataInspectionTimeout)
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func resumeOnce(_ result: FeedbackAttachmentMetadataInspection) {
                lock.lock()
                guard !resumed else { lock.unlock(); return }
                resumed = true
                lock.unlock()
                continuation.resume(returning: result)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                resumeOnce(.transientIOError(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
            }
            Self.attachmentIOQueue.async {
                let acquired = Self.attachmentInspectionGate.wait(timeout: .now() + timeout) == .success
                guard acquired else {
                    resumeOnce(.transientIOError(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                    return
                }
                defer { Self.attachmentInspectionGate.signal() }
                threadHook?(Thread.isMainThread)
                resumeOnce(inspector(incidentID))
            }
        }
    }

    private func applyDeleteJobBinding(from inspection: FeedbackAttachmentMetadataInspection, forceRebind: Bool) {
        switch inspection {
        case .absent:
            displayedDeleteJobState = .none
            deleteAttachment.isHidden = true
            deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment")
        case .loaded(let meta):
            if forceRebind {
                displayedDeleteJobState = .keyed(meta.key)
            } else if case .none = displayedDeleteJobState {
                displayedDeleteJobState = .keyed(meta.key)
            }
            deleteAttachment.isHidden = false
            if case .keyed = displayedDeleteJobState {
                deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment")
            }
        case .transientIOError:
            // Preserve the local deletion record on transient I/O/permission failures and offer Retry (H10-01).
            if forceRebind || displayedDeleteJobState == .none {
                displayedDeleteJobState = .transientReadFailure
                deleteAttachment.title = ErrorFeedback.text("Retry Reading Attachment")
            }
            deleteAttachment.isHidden = false
        case .corruptJournal:
            // Confirmed corruption: separate explicit local-discard action with remote-retention warning (H10-01).
            if forceRebind || displayedDeleteJobState == .none {
                displayedDeleteJobState = .corruptJournal
                deleteAttachment.title = ErrorFeedback.text("Discard Damaged Local Record…")
            }
            deleteAttachment.isHidden = false
        }
    }

    private func hasPersistedJob() -> Bool {
        guard let cachedMetadataInspection else {
            return displayedDeleteJobState != .none
        }
        switch cachedMetadataInspection {
        case .absent:
            return false
        case .loaded, .transientIOError, .corruptJournal:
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
            customDiagnostics: draft.customDiagnostics,
            materialRevision: draft.materialRevision,
            fingerprint: fingerprint ?? draft.attachmentFingerprint,
            zipSHA256: zipSHA256 ?? draft.attachmentZipSHA256
        )
    }

    private func matchesSelection(_ a: ConsentSnapshot, _ b: ConsentSnapshot) -> Bool {
        a.includeDocument == b.includeDocument &&
        a.shareAttachment == b.shareAttachment &&
        a.includeDiagnostics == b.includeDiagnostics &&
        a.document == b.document &&
        a.mode == b.mode &&
        a.resources == b.resources &&
        a.notes == b.notes &&
        a.customDiagnostics == b.customDiagnostics &&
        a.materialRevision == b.materialRevision
    }

    /// True if the package contents (excluding public-sharing visibility) match a previously prepared ZIP.
    private func matchesPackageInputs(_ a: ConsentSnapshot, _ b: ConsentSnapshot) -> Bool {
        matchesPackageInputsIgnoringMaterialRevision(a, b) &&
        a.materialRevision == b.materialRevision
    }

    private func matchesPackageInputsIgnoringMaterialRevision(_ a: ConsentSnapshot, _ b: ConsentSnapshot) -> Bool {
        a.includeDocument == b.includeDocument &&
        a.includeDiagnostics == b.includeDiagnostics &&
        a.document == b.document &&
        a.mode == b.mode &&
        a.resources == b.resources &&
        (!a.includeDiagnostics || a.notes == b.notes) &&
        a.customDiagnostics == b.customDiagnostics
    }

    private func persistedBlockingMessage() -> String? {
        guard case .loaded(let job) = cachedMetadataInspection else {
            return nil
        }
        let info = Self.restoredStatusMessage(for: job)
        return info.blocksUpload ? info.text : nil
    }

    private func refreshAttachmentInfoFromPersistedState(fallback: String? = nil) {
        if case .loaded(let job) = cachedMetadataInspection {
            let info = Self.restoredStatusMessage(for: job)
            attachmentInfo.stringValue = draft.documentName + " · " + info.text
        } else if let fallback {
            attachmentInfo.stringValue = fallback
        } else if !draft.includeDocument {
            attachmentInfo.stringValue = ErrorFeedback.text("Document excluded.")
        }
    }

    private var awaitingInitialPersistedJobMetadata: Bool {
        !isQuickLookFallback && draft.includeDocument && (draft.preparedAttachmentJobKey != nil || draft.restoredUpload) && cachedMetadataInspection == nil && metadataRefreshInFlight
    }

    private func updateSubmitAvailability() {
        let hasJob = hasPersistedJob()
        if let cachedMetadataInspection {
            applyDeleteJobBinding(from: cachedMetadataInspection, forceRebind: false)
        } else if !hasJob {
            displayedDeleteJobState = .none
            deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment")
        }
        deleteAttachment.isHidden = isQuickLookFallback || !hasJob
        if uploadTask != nil || isReplacingDocument || verifyingReviewedResources || awaitingInitialPersistedJobMetadata {
            submit.isEnabled = false
            return
        }
        if !isQuickLookFallback && draft.includeDocument, let blocked = persistedBlockingMessage() {
            submit.isEnabled = false
            attachmentInfo.stringValue = draft.documentName + " · " + blocked
        } else {
            submit.isEnabled = true
        }
    }

    private func setEditingEnabled(_ enabled: Bool) {
        let effective = enabled && !isReplacingDocument
        submit.isEnabled = effective && !verifyingReviewedResources && !awaitingInitialPersistedJobMetadata && (isQuickLookFallback || !draft.includeDocument || persistedBlockingMessage() == nil)
        includeFile.isEnabled = effective && !isQuickLookFallback
        shareFile.isEnabled = effective && !isQuickLookFallback && draft.includeDocument
        chooseFileButton.isEnabled = enabled && !isQuickLookFallback
        includeDiagnosticsCheckbox.isEnabled = effective
        deleteAttachment.isEnabled = enabled && !isQuickLookFallback
        notes.isEditable = enabled
    }

    private func syncIncludeDocumentTitle() {
        switch draft.materialContext?.windowScope ?? .full {
        case .full:
            includeFile.title = ErrorFeedback.text("Include current document")
        case .head:
            includeFile.title = ErrorFeedback.text("Include captured preview excerpt (beginning)")
        case .tail:
            includeFile.title = ErrorFeedback.text("Include captured preview excerpt (end)")
        case .unknown:
            includeFile.title = ErrorFeedback.text("Include captured file content")
        }
    }

    internal var includeDocumentTitleForTesting: String { includeFile.title }

    func textDidChange(_ notification: Notification) {
        guard uploadTask == nil else { return }
        pendingConsent = nil
        draft.notes = notes.string
        draft.textEditRevision = ErrorFeedback.nextEditRevision(for: draft.incident.id)
        displayedTextEditRevision = draft.textEditRevision
        let hadActiveVerify = verifyingReviewedResources
        if !isQuickLookFallback && draft.includeDiagnostics {
            // Editing notes changes `diagnostics.txt` inside the ZIP: invalidate any in-flight restored-ZIP
            // verification, local review, and any previously confirmed upload receipt while preserving
            // `preparedAttachmentJobKey` so the old upload remains deletable (Q9-02, Q20-01).
            cancelActivePrepare()
            cancelActiveVerify()
            reviewedPackage = nil
            draft.attachmentURL = nil
            draft.attachmentFingerprint = nil
            draft.attachmentZipSHA256 = nil
            draft.attachmentZipVerified = false
            draft.clearUploadedReceipt()
            revealFile.isEnabled = false
        }
        // Preserve browser-launch failure fallback actions across note edits until browser retry succeeds (H7-16).
        // Revalidate any active Quick Look payload-size error as the user shortens notes so pending
        // "Continue in FluxMarkdown" recovery restores automatically once the payload fits (Q26-10).
        revalidateQuickLookPayloadSizeErrorIfNeeded()
        syncManualCopyFallbackIfVisible()
        updateStatus(failed: nil)
        // Recompute submission availability and rebuild local ZIP after invalidating review during
        // verification/preparation without carrying forward prior consent (Q16-06).
        if !isQuickLookFallback && draft.includeDiagnostics {
            if draft.includeDocument {
                updateSubmitAvailability()
                prepareAttachment(consent: nil, deferIfSlotBusy: true)
            } else {
                if hadActiveVerify {
                    attachmentInfo.stringValue = ErrorFeedback.text("Document excluded.")
                }
                updateSubmitAvailability()
            }
        }
    }

    private func isPrefilledFeedbackURLTruncated() -> Bool {
        draft.incident.feedbackURLWithMetadata(
            includeDiagnostics: draft.includeDiagnostics,
            notes: notes.string,
            attachment: draft.effectiveUploadedAttachmentURL,
            attachmentReference: draft.effectiveUploadedAttachmentReference,
            customDiagnostics: draft.customDiagnostics
        ).truncated
    }

    private func syncDiagnosticsIndicator() {
        if draft.includeDiagnostics {
            diagnosticsIndicator.image = FeedbackPanelStyle.symbol("checkmark.circle.fill", pointSize: 13, weight: .medium)
            diagnosticsIndicator.contentTintColor = .systemGreen
        } else {
            diagnosticsIndicator.image = FeedbackPanelStyle.symbol("circle.dashed", fallbacks: ["minus.circle"], pointSize: 13, weight: .medium)
            diagnosticsIndicator.contentTintColor = .tertiaryLabelColor
        }
    }

    private func syncAttachmentStatusIcon(for text: String) {
        let excluded = ErrorFeedback.text("Document excluded.")
        let preparing = ErrorFeedback.text("Preparing current document…")
        let uploading = ErrorFeedback.text("Uploading and verifying attachment…")
        let uploadingShort = ErrorFeedback.text("Uploading attachment…")
        let ready = ErrorFeedback.text("ZIP ready locally; not uploaded.")
        let verified = ErrorFeedback.text("Attachment uploaded and download verified.")
        let submitted = ErrorFeedback.text("Attachment submitted privately; maintainers retrieve it through audited access, and host administrators have storage access.")
        let deleted = ErrorFeedback.text("Uploaded attachment deleted.")
        let discarded = ErrorFeedback.text("Local attachment draft discarded.")
        let noServer = ErrorFeedback.text("No server upload was found; local draft removed.")

        if text.isEmpty || text == excluded || text == discarded || text == noServer {
            attachmentIconView.image = FeedbackPanelStyle.symbol("minus.circle", pointSize: 13, weight: .medium)
            attachmentIconView.contentTintColor = .tertiaryLabelColor
            attachmentInfo.textColor = .secondaryLabelColor
        } else if text.contains(preparing) || text.contains(uploading) || text.contains(uploadingShort) {
            attachmentIconView.image = FeedbackPanelStyle.symbol("arrow.triangle.2.circlepath", fallbacks: ["clock"], pointSize: 13, weight: .medium)
            attachmentIconView.contentTintColor = .controlAccentColor
            attachmentInfo.textColor = .labelColor
        } else if text.contains(ready) || text.contains(verified) || text.contains(submitted) || text.contains(deleted) {
            attachmentIconView.image = FeedbackPanelStyle.symbol("checkmark.circle.fill", pointSize: 13, weight: .medium)
            attachmentIconView.contentTintColor = .systemGreen
            attachmentInfo.textColor = .labelColor
        } else {
            attachmentIconView.image = FeedbackPanelStyle.symbol("exclamationmark.triangle.fill", pointSize: 13, weight: .medium)
            attachmentIconView.contentTintColor = .systemOrange
            attachmentInfo.textColor = .labelColor
        }
    }

    private func syncStatusBannerAppearance(for text: String, explicitTone: FeedbackStatusBanner.Tone? = nil) {
        guard let banner = statusBanner else { return }
        banner.isHidden = text.isEmpty && failureActions.isHidden
        guard !banner.isHidden else { return }
        if let explicitTone {
            banner.applyTone(explicitTone)
            return
        }
        let copied = ErrorFeedback.text("Report copied.")
        let saved = ErrorFeedback.text("Report saved.")
        let restored = ErrorFeedback.text("Restored previous draft notes.")
        let infoDefault = ErrorFeedback.githubSubmissionDisclosure(includeDiagnostics: true)
        let infoExcluded = ErrorFeedback.githubSubmissionDisclosure(includeDiagnostics: false)
        let truncatedMsg = ErrorFeedback.text("GitHub prefill is shortened for URL limits. Use Copy Report or Save Report to include the full text.")
        let truncatedQuickLookMsg = ErrorFeedback.text("GitHub prefill is shortened for URL limits. Use Copy Report to include the full text.")
        let legacyMsg = ErrorFeedback.text("Legacy restored report: review diagnostic text before continuing.")
        let changedMsg = ErrorFeedback.text("Referenced files changed since review. Review the updated attachment before continuing.")
        let pendingDelMsg = ErrorFeedback.text("Deletion pending confirmation. Keep this entry and retry Delete shortly.")

        if text == copied || text == saved || text == restored {
            banner.applyTone(.success)
        } else if (text == infoDefault || text == infoExcluded) && !browserLaunchFailed && hostHandoffFailure == nil {
            banner.applyTone(.info)
        } else if hostHandoffFailure?.outcome == .unconfirmedTimeout {
            banner.applyTone(.warning)
        } else if text.contains(truncatedMsg) || text.contains(truncatedQuickLookMsg) || text == legacyMsg || text == changedMsg || text == pendingDelMsg || text == draft.handoffMaterialUnavailableNotice {
            banner.applyTone(.warning)
        } else if browserLaunchFailed || hostHandoffFailure != nil || !failureActions.isHidden {
            banner.applyTone(.error)
        } else {
            banner.applyTone(.warning)
        }
    }

    private func fitWindowHeightToContent(animated: Bool, visibleFrame: NSRect? = nil) {
        guard let window, let rootView = window.contentView else { return }
        rootView.layoutSubtreeIfNeeded()
        guard let scrollView = rootView.subviews.first(where: { $0 is NSScrollView }) as? NSScrollView,
              let docView = scrollView.documentView else { return }
        docView.layoutSubtreeIfNeeded()
        let contentHeight = docView.fittingSize.height
        let nonScrollHeight = rootView.subviews
            .filter { !($0 is NSScrollView) }
            .reduce(CGFloat(0)) { $0 + $1.fittingSize.height }
        let screenFrame = visibleFrame ?? window.screen?.visibleFrame ?? (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let titlebarHeight = window.frame.height - window.contentLayoutRect.height
        let maxH = max(window.minSize.height, floor(screenFrame.height - 56))
        let desiredTotal = ceil(contentHeight + nonScrollHeight + titlebarHeight + 8)
        let clampedHeight = min(maxH, max(window.minSize.height, desiredTotal))
        if technical.isHidden {
            collapsedPreferredHeight = clampedHeight
        }
        var frame = window.frame
        let delta = clampedHeight - frame.height
        guard abs(delta) > 2 else { return }
        frame.origin.y -= delta
        frame.size.height = clampedHeight
        if frame.minY < screenFrame.minY + 12 {
            frame.origin.y = screenFrame.minY + 12
        }
        window.setFrame(frame, display: true, animate: animated)
    }

    private static func hostHandoffMessage(
        for failure: ErrorFeedback.QuickLookHostHandoffFailure,
        isQuickLookFallback: Bool
    ) -> String {
        switch (failure.action, failure.outcome) {
        case (.hostMaterials, .unconfirmedTimeout):
            return ErrorFeedback.text(
                isQuickLookFallback
                    ? "FluxMarkdown did not confirm opening to attach materials. It may still open—wait a moment, retry the same request, or copy this report."
                    : "FluxMarkdown did not confirm opening to attach materials. It may still open—wait a moment, retry the same request, or copy or save this report."
            )
        case (.hostMaterials, _):
            return ErrorFeedback.text(
                isQuickLookFallback
                    ? "FluxMarkdown could not be opened to attach materials. Copy this report, or try opening FluxMarkdown again."
                    : "FluxMarkdown could not be opened to attach materials. Copy or save this report, or try opening FluxMarkdown again."
            )
        case (.hostFollowUp, .unconfirmedTimeout):
            return ErrorFeedback.text("FluxMarkdown did not confirm opening My Feedback. It may still open—wait a moment or retry the same request.")
        case (.hostFollowUp, _):
            return ErrorFeedback.text("FluxMarkdown could not be opened to show My Feedback. Try opening My Feedback again, or open FluxMarkdown directly.")
        }
    }

    private func syncManualCopyFallbackIfVisible() {
        guard let box = manualCopyBox, !box.isHidden else { return }
        draft.notes = notes.string
        manualCopyText.string = draft.finalReportText
    }

    private static func payloadSizeErrorMessage(
        for violation: ErrorFeedback.QuickLookPayloadLimitViolation
    ) -> String {
        switch violation {
        case .notesExceeded:
            return ErrorFeedback.text("The feedback description is too long to send directly from Quick Look (maximum 8,000 bytes). Shorten the description or copy the full report.")
        case .combinedPayloadExceeded:
            return ErrorFeedback.text("The combined report and captured fragment exceed Quick Look's handoff size limit (16 KB). Copy the full report, shorten the notes, or continue without the captured fragment.")
        case .invalidTransferMetadata:
            return ErrorFeedback.text("This document capture could not be handed off from Quick Look. Copy the report, or open FluxMarkdown directly to attach the file.")
        }
    }

    private func revalidateQuickLookPayloadSizeErrorIfNeeded() {
        guard let pendingValidation = quickLookPayloadSizeValidationAction else { return }
        draft.notes = notes.string
        let violation: ErrorFeedback.QuickLookPayloadLimitViolation?
        switch pendingValidation {
        case .hostMaterials:
            violation = ErrorFeedback.quickLookFeedbackRequestLimitViolation(draft, review: false, materialReview: true)
        case .directGitHub:
            violation = ErrorFeedback.quickLookFeedbackRequestLimitViolation(draft, review: false, materialReview: false)
        default:
            violation = ErrorFeedback.quickLookFeedbackRequestLimitViolation(draft, review: true, materialReview: false)
        }
        quickLookPayloadSizeViolation = violation
        if violation == nil {
            quickLookPayloadSizeValidationAction = nil
        }
    }

    func presentQuickLookPayloadSizeError(
        for transport: ErrorFeedback.QuickLookFeedbackTransport,
        violation: ErrorFeedback.QuickLookPayloadLimitViolation
    ) {
        showQuickLookPayloadSizeError(for: transport, violation: violation)
    }

    private func showQuickLookPayloadSizeError(
        for transport: ErrorFeedback.QuickLookFeedbackTransport,
        violation: ErrorFeedback.QuickLookPayloadLimitViolation = .notesExceeded
    ) {
        // Keep `hostHandoffFailure` intact across local input validation so shortening notes
        // restores "Continue in FluxMarkdown" without restarting the materials flow (Q26-10).
        // When the combined payload (escaped sample + notes + metadata) overflows 16 KB, keep the
        // retry button available as "Continue Without Fragment" so the user can still proceed
        // cleanly while keeping their description intact (Q29-27).
        if transport == .directGitHub {
            browserLaunchFailed = false
            browserLaunchUnconfirmed = false
        }
        // Q31-09: Only offer "Continue Without Fragment" when a non-mutating check confirms that
        // dropping the captured sample actually resolves the overflow; otherwise keep the fragment
        // intact and direct the user to shorten the description.
        let effectiveViolation: ErrorFeedback.QuickLookPayloadLimitViolation
        if violation == .combinedPayloadExceeded
            && !ErrorFeedback.canResolvePayloadOverflowByDroppingSample(draft, transport: transport) {
            effectiveViolation = .notesExceeded
        } else {
            effectiveViolation = violation
        }
        quickLookPayloadSizeValidationAction = transport
        quickLookPayloadSizeViolation = effectiveViolation
        if effectiveViolation == .combinedPayloadExceeded
            && (transport == .hostMaterials || transport == .hostDocumentReview)
            && draft.materialContext?.sample != nil {
            hostHandoffRetryButton.title = ErrorFeedback.text("Continue Without Fragment")
            hostHandoffRetryButton.isHidden = false
        } else {
            hostHandoffRetryButton.isHidden = true
        }
        let wasHidden = failureActions.isHidden
        failureActions.isHidden = false
        setActionableStatusError(Self.payloadSizeErrorMessage(for: effectiveViolation))
        if wasHidden != failureActions.isHidden {
            fitWindowHeightToContent(animated: false)
        }
    }

    func clearHostHandoffFailure(
        matching action: ErrorFeedback.QuickLookHostHandoffAction? = nil,
        attemptToken: UInt64? = nil
    ) {
        // QS-15: Record confirmed attempt token per action even when no failure banner is visible
        // so a delayed older timeout/failure can never reopen recovery after a newer success.
        if let action, let attemptToken, attemptToken > 0 {
            latestConfirmedHostHandoffTokenByAction[action] = max(
                latestConfirmedHostHandoffTokenByAction[action] ?? 0,
                attemptToken
            )
        }
        guard hostHandoffFailure != nil || quickLookPayloadSizeValidationAction != nil else { return }
        if let action {
            // Q32-06: Only retire recovery controls belonging to the exact action & non-superseded
            // attempt so My Feedback succeeding never erases an unresolved Materials failure or
            // pending fragment-size recovery (and vice versa).
            var changed = false
            if let existing = hostHandoffFailure, existing.action == action {
                if attemptToken == nil || existing.attemptToken == 0 || existing.attemptToken <= attemptToken! {
                    hostHandoffFailure = nil
                    changed = true
                }
            }
            if let pendingTransport = quickLookPayloadSizeValidationAction {
                let transportMatchesAction = (action == .hostMaterials && pendingTransport == .hostMaterials)
                    || (action == .hostFollowUp && pendingTransport == .hostFollowUp)
                if transportMatchesAction {
                    quickLookPayloadSizeValidationAction = nil
                    quickLookPayloadSizeViolation = nil
                    changed = true
                }
            }
            guard changed else { return }
            updateStatus(failed: nil)
            return
        }
        hostHandoffFailure = nil
        quickLookPayloadSizeValidationAction = nil
        quickLookPayloadSizeViolation = nil
        updateStatus(failed: nil)
    }

    @objc private func retryHostHandoffAction() {
        if hasSyncedDisplayedNotes {
            draft.notes = notes.string
        }
        // Q29-27 & Q31-09: Allow continuing without the captured sample fragment ONLY when a
        // non-mutating check confirms that dropping `sample` resolves the overflow.
        if quickLookPayloadSizeViolation == .combinedPayloadExceeded,
           let pendingTransport = quickLookPayloadSizeValidationAction,
           (pendingTransport == .hostMaterials || pendingTransport == .hostDocumentReview),
           let ctx = draft.materialContext, ctx.sample != nil {
            guard ErrorFeedback.canResolvePayloadOverflowByDroppingSample(draft, transport: pendingTransport) else {
                showQuickLookPayloadSizeError(for: pendingTransport, violation: .notesExceeded)
                return
            }
            draft.materialContext = FeedbackMaterialContext(
                document: ctx.document,
                sample: nil,
                originalURL: ctx.originalURL,
                provenance: ctx.provenance,
                displayName: ctx.displayName,
                startLineOffset: ctx.startLineOffset,
                mode: ctx.mode,
                sourceFormat: ctx.sourceFormat,
                windowScope: ctx.windowScope,
                startLineUnknown: ctx.startLineUnknown
            )
            quickLookPayloadSizeValidationAction = nil
            quickLookPayloadSizeViolation = nil
            if pendingTransport == .hostMaterials {
                ErrorFeedback.retryHostHandoff(draft, action: .hostMaterials)
            } else {
                ErrorFeedback.report(draft, review: true)
            }
            return
        }
        // Q29-20: When reply tracking failed after GitHub opened, allow retrying tracking alone
        // without opening another GitHub tab even after editing notes or diagnostics.
        if hostHandoffFailure == nil && replyTrackingPending {
            ErrorFeedback.retryReplyTracking(draft)
            return
        }
        guard let failure = hostHandoffFailure else { return }
        if isQuickLookFallback && failure.action == .hostMaterials,
           let violation = ErrorFeedback.quickLookFeedbackRequestLimitViolation(draft, review: false, materialReview: true) {
            showQuickLookPayloadSizeError(for: .hostMaterials, violation: violation)
            return
        }
        quickLookPayloadSizeValidationAction = nil
        quickLookPayloadSizeViolation = nil
        ErrorFeedback.retryHostHandoff(draft, action: failure.action)
    }

    /// Advances `statusErrorRevision` whenever any new actionable error or pending-confirmation
    /// warning is displayed so a delayed Save Report completion never overwrites it (Q21-08).
    private func setActionableStatusError(_ message: String) {
        statusErrorRevision &+= 1
        status.stringValue = message
        syncStatusBannerAppearance(for: message)
    }

    /// Marks the current actionable error as originating from an attachment deletion attempt so
    /// every subsequent terminal deletion success clears that stale warning while preserving any
    /// unrelated newer failure that advanced `statusErrorRevision` afterward (H32-07).
    private func setDeleteActionableStatusError(_ message: String) {
        setActionableStatusError(message)
        deleteStatusErrorRevision = statusErrorRevision
    }

    private func clearDeleteStatusErrorIfCurrent() {
        guard let rev = deleteStatusErrorRevision, rev == statusErrorRevision else {
            deleteStatusErrorRevision = nil
            return
        }
        deleteStatusErrorRevision = nil
        updateStatus(failed: nil, rebuildAttachmentIfNeeded: false)
    }

    /// Applies a browser-launch completion strictly to browser-launch and reply-tracking state for
    /// non-superseded attempts, leaving independent `hostHandoffFailure` (`My Feedback` / `Materials`)
    /// and host payload-validation state untouched (Q34-08).
    func updateBrowserLaunchOutcome(
        failed: Bool,
        unconfirmed: Bool = false,
        trackingPending: Bool? = nil,
        attemptToken: UInt64 = 0
    ) {
        if !failed && attemptToken > 0 && latestBrowserLaunchFailureToken > attemptToken {
            return
        }
        if failed {
            latestBrowserLaunchFailureToken = max(latestBrowserLaunchFailureToken, attemptToken)
            browserLaunchFailed = true
            browserLaunchUnconfirmed = unconfirmed
            replyTrackingPending = false
            statusErrorRevision &+= 1
        } else {
            browserLaunchFailed = false
            browserLaunchUnconfirmed = false
            if let trackingPending {
                replyTrackingPending = trackingPending
                if trackingPending { statusErrorRevision &+= 1 }
            } else {
                replyTrackingPending = false
            }
            if quickLookPayloadSizeValidationAction == .directGitHub {
                quickLookPayloadSizeValidationAction = nil
                quickLookPayloadSizeViolation = nil
            }
        }
        updateStatus(failed: nil, rebuildAttachmentIfNeeded: false)
    }

    func updateStatus(
        failed: Bool?,
        unconfirmed: Bool = false,
        hostHandoffFailure newHostFailure: ErrorFeedback.QuickLookHostHandoffFailure? = nil,
        trackingPending: Bool? = nil,
        rebuildAttachmentIfNeeded: Bool = true,
        deliveryTransport: ErrorFeedback.QuickLookFeedbackTransport? = nil
    ) {
        if let failed {
            browserLaunchFailed = failed
            browserLaunchUnconfirmed = failed && unconfirmed
            if failed {
                browserLaunchDeliveryTransport = deliveryTransport ?? draft.lastFailedQuickLookTransport
                quickLookPayloadSizeValidationAction = nil
                quickLookPayloadSizeViolation = nil
                hostHandoffFailure = nil
                replyTrackingPending = false
                statusErrorRevision &+= 1
            } else {
                // Q34-08: Browser launch succeeding must NOT wipe an independent My Feedback /
                // Materials hostHandoffFailure or host payload validation state.
                if quickLookPayloadSizeValidationAction == .directGitHub {
                    quickLookPayloadSizeValidationAction = nil
                    quickLookPayloadSizeViolation = nil
                }
                if let trackingPending {
                    replyTrackingPending = trackingPending
                    if trackingPending { statusErrorRevision &+= 1 }
                } else {
                    replyTrackingPending = false
                }
            }
        } else if let trackingPending {
            replyTrackingPending = trackingPending
            if trackingPending { statusErrorRevision &+= 1 }
        }
        if let newHostFailure {
            let confirmedFloor = latestConfirmedHostHandoffTokenByAction[newHostFailure.action] ?? 0
            if newHostFailure.attemptToken > 0 && newHostFailure.attemptToken <= confirmedFloor {
                // QS-15: Ignore stale host handoff failure from before a newer confirmed success.
            } else if let existing = hostHandoffFailure,
               existing.attemptToken > 0,
               newHostFailure.attemptToken > 0,
               newHostFailure.attemptToken < existing.attemptToken {
                // Ignore stale host handoff failure older than a newer host handoff attempt.
            } else {
                hostHandoffFailure = newHostFailure
                browserLaunchFailed = false
                browserLaunchUnconfirmed = false
                quickLookPayloadSizeValidationAction = nil
                quickLookPayloadSizeViolation = nil
                statusErrorRevision &+= 1
            }
        }
        let isFailed = browserLaunchFailed
        let isUnconfirmed = browserLaunchFailed && browserLaunchUnconfirmed
        let activeHostFailure = hostHandoffFailure
        let isTrackingPending = replyTrackingPending
        let hasSizeValidationError = quickLookPayloadSizeValidationAction != nil
        let truncated = isPrefilledFeedbackURLTruncated()
        // Q33-13: Always derive submit button accessibility help from the CURRENT diagnostics
        // toggle on every status update (including truncated-prefill and warning branches) so
        // VoiceOver never announces stale inclusion state after toggling diagnostics.
        let liveDisclosure = ErrorFeedback.githubSubmissionDisclosure(includeDiagnostics: draft.includeDiagnostics)
        submit.setAccessibilityHelp(liveDisclosure)
        // Keep Copy Report (and Save Report in host mode) reachable whenever browser launch failed,
        // host handoff failed/unconfirmed, local payload validation failed, OR prefill truncates (H6-21, H7-16, Q20-08, Q25-07, Q26-10, Q29-20).
        let wasHidden = failureActions.isHidden
        failureActions.isHidden = !(isFailed || activeHostFailure != nil || hasSizeValidationError || truncated || isTrackingPending)
        var semanticTone: FeedbackStatusBanner.Tone? = nil
        if hasSizeValidationError {
            let violation = quickLookPayloadSizeViolation ?? .notesExceeded
            if violation == .combinedPayloadExceeded,
               let pendingTransport = quickLookPayloadSizeValidationAction,
               (pendingTransport == .hostMaterials || pendingTransport == .hostDocumentReview),
               draft.materialContext?.sample != nil {
                hostHandoffRetryButton.title = ErrorFeedback.text("Continue Without Fragment")
                hostHandoffRetryButton.isHidden = false
            } else {
                hostHandoffRetryButton.isHidden = true
            }
            status.stringValue = Self.payloadSizeErrorMessage(for: violation)
        } else if let activeHostFailure {
            hostHandoffRetryButton.title = ErrorFeedback.text(
                activeHostFailure.action == .hostMaterials ? "Continue in FluxMarkdown" : "Open My Feedback"
            )
            hostHandoffRetryButton.isHidden = false
            status.stringValue = Self.hostHandoffMessage(for: activeHostFailure, isQuickLookFallback: isQuickLookFallback)
        } else if isTrackingPending {
            hostHandoffRetryButton.title = ErrorFeedback.text("Retry Reply Tracking")
            hostHandoffRetryButton.isHidden = false
            status.stringValue = ErrorFeedback.text("GitHub opened, but automatic reply tracking could not be registered right now. Open My Feedback in FluxMarkdown to track this report.")
        } else {
            hostHandoffRetryButton.isHidden = true
            if isFailed {
                status.stringValue = ErrorFeedback.text(
                    IncidentNotice.fallbackStatusKey(
                        transport: browserLaunchDeliveryTransport,
                        unconfirmed: isUnconfirmed,
                        isQuickLookFallback: isQuickLookFallback
                    )
                )
            } else if let handoffNote = draft.handoffMaterialUnavailableNotice {
                status.stringValue = handoffNote
            } else if draft.requiresDiagnosticsReview {
                status.stringValue = ErrorFeedback.text("Legacy restored report: review diagnostic text before continuing.")
            } else if truncated {
                status.stringValue = ErrorFeedback.text(
                    isQuickLookFallback
                        ? "GitHub prefill is shortened for URL limits. Use Copy Report to include the full text."
                        : "GitHub prefill is shortened for URL limits. Use Copy Report or Save Report to include the full text."
                )
            } else {
                // Q32-08, H32-08 & Q34-16: Reflect live `draft.includeDiagnostics` in visible
                // disclosure with explicit `.info` tone for both included and excluded variants.
                status.stringValue = liveDisclosure
                semanticTone = .info
            }
        }
        syncStatusBannerAppearance(for: status.stringValue, explicitTone: semanticTone)
        if wasHidden != failureActions.isHidden {
            fitWindowHeightToContent(animated: false)
        }
        if rebuildAttachmentIfNeeded && !isQuickLookFallback && draft.includeDiagnostics && draft.includeDocument {
            updateSubmitAvailability()
            prepareAttachment(consent: nil, deferIfSlotBusy: true)
        }
    }
    private func expandTechnicalPanel() {
        technical.isHidden = false
        disclosure.state = .on
        disclosure.title = "▾ " + ErrorFeedback.text("Diagnostic report")
        disclosure.setAccessibilityValue(ErrorFeedback.text("expanded"))
        fitWindowHeightToContent(animated: false)
    }
    @objc private func toggleTechnical(_ sender: NSButton) {
        technical.isHidden = sender.state != .on
        sender.title = (technical.isHidden ? "▸ " : "▾ ") + ErrorFeedback.text("Diagnostic report")
        sender.setAccessibilityValue(ErrorFeedback.text(technical.isHidden ? "collapsed" : "expanded"))
        if !technical.isHidden {
            if draft.requiresDiagnosticsReview {
                draft.requiresDiagnosticsReview = false
                updateStatus(failed: nil)
            }
        }
        fitWindowHeightToContent(animated: false)
    }
    @objc private func toggle(_ sender: NSButton) {
        guard uploadTask == nil else { sender.state = draft.includeDiagnostics ? .on : .off; return }
        pendingConsent = nil
        reviewedPackage = nil
        cancelActivePrepare()
        cancelActiveVerify()
        let notesBeforeToggle = draft.notes
        draft.includeDiagnostics = sender.state == .on
        // QS-02: If toggling diagnostics regenerated untouched auto-generated summary notes
        // (adding/removing App version), immediately reflect the regenerated text in the editor so
        // Copy Report and Continue never overwrite the regenerated draft with stale editor text!
        if draft.notes != notesBeforeToggle {
            notes.string = draft.notes
            displayedTextEditRevision = draft.textEditRevision
        }
        draft.diagnosticsEditRevision = ErrorFeedback.nextEditRevision(for: draft.incident.id)
        displayedDiagnosticsEditRevision = draft.diagnosticsEditRevision
        displayedIncludeDiagnostics = draft.includeDiagnostics
        draft.explicitDiagnosticsChoice = true
        draft.requiresDiagnosticsReview = false
        // Invalidate any previously confirmed upload receipt when diagnostics inclusion changes,
        // while keeping `preparedAttachmentJobKey` intact so the prior upload stays deletable (Q20-01).
        draft.clearUploadedReceipt()
        syncDiagnosticsIndicator()
        revalidateQuickLookPayloadSizeErrorIfNeeded()
        syncManualCopyFallbackIfVisible()
        updateStatus(failed: nil)
        prepareAttachment()
    }
    @objc private func dismiss() { window?.close() }

    private static func restoredStatusMessage(for job: FeedbackAttachmentJob) -> (text: String, blocksUpload: Bool) {
        switch job.displayUploadState {
        case .staged:
            return (ErrorFeedback.text("ZIP ready locally; not uploaded."), false)
        case .uploading:
            return (ErrorFeedback.text("Uploading attachment…"), false)
        case .uncertain:
            if job.uncertainDeletionRequestedAt != nil {
                return (ErrorFeedback.text("Deletion pending confirmation. Retry Delete shortly to confirm removal."), true)
            }
            // Q30-14: A confirmed server receipt-ID conflict blocks Continue until Delete reconciles it.
            if job.receiptIDConflictDetected == true {
                return (ErrorFeedback.text("A different uploaded attachment already exists on the server for this report. Delete the uploaded attachment before retrying, or uncheck the attachment to continue."), true)
            }
            return (ErrorFeedback.text("Upload status unconfirmed. Continue to verify receipt or Delete to cancel."), false)
        case .uploaded:
            return (ErrorFeedback.text("A previous upload is saved. Continue to verify its receipt."), false)
        case .revoked:
            return (ErrorFeedback.text("Uploaded attachment deleted."), true)
        }
    }

    private func prepareAttachment(consent: ConsentSnapshot? = nil, deferIfSlotBusy: Bool = false) {
        guard uploadTask == nil, !isReplacingDocument else { return }
        if isQuickLookFallback {
            submit.title = ErrorFeedback.text("Continue Without Attachment…")
            submit.isEnabled = true
            return
        }
        cancelActiveVerify()
        submit.title = ErrorFeedback.text((!isQuickLookFallback && draft.includeDocument) ? "Upload Attachment and Continue…" : "Continue Without Attachment…")
        submit.isEnabled = !awaitingInitialPersistedJobMetadata
        shareFile.isEnabled = draft.includeDocument
        guard draft.includeDocument else {
            pendingPrepareRebuildAfterSlotRelease = false
            activePrepareCancel?.cancel()
            activePrepareCancel = nil
            activePrepareToken = nil
            retireSupersededTemporaryAttachments(keeping: nil)
            draft.attachmentURL = nil
            draft.attachmentZipVerified = false
            draft.clearUploadedReceipt()
            syncManualCopyFallbackIfVisible()
            reviewedPackage = nil
            attachmentInfo.stringValue = ErrorFeedback.text("Document excluded."); revealFile.isEnabled = false
            pendingConsent = nil
            updateSubmitAvailability()
            if let consent, !consent.includeDocument { openFeedback(draft) }
            return
        }
        // Fast non-blocking adoption of an already-hydrated restored upload (Q7-22, Q11-15) using
        // cached off-main metadata projection with ZERO main-thread disk I/O.
        if case .loaded(let jobMeta) = cachedMetadataInspection,
           jobMeta.includeDiagnostics == draft.includeDiagnostics,
           (jobMeta.sharePublic ?? false) == draft.shareAttachment,
           (!draft.includeDiagnostics || jobMeta.notes == notes.string),
           !draft.requiresDiagnosticsReview,
           jobMeta.customDiagnosticsSHA256 == draft.customDiagnosticsDigest,
           let jobSHA = jobMeta.zipSHA256 {
            let fingerprintMatches: Bool
            if let existingFP = draft.attachmentFingerprint {
                fingerprintMatches = (jobMeta.fingerprint == existingFP)
            } else {
                fingerprintMatches = draft.restoredUpload && !draft.explicitMaterialSelection
            }
            // Require explicit session-verified ZIP proof (`draft.attachmentZipVerified`) so a
            // corrupt or truncated restored ZIP can never appear "ZIP ready locally" (Q8-08).
            let preVerifiedOnBackground = (draft.attachmentZipVerified && draft.attachmentURL == jobMeta.zip && draft.attachmentZipSHA256 == jobSHA && draft.preparedAttachmentJobKey == jobMeta.key)
            if fingerprintMatches && preVerifiedOnBackground {
                activePrepareCancel?.cancel()
                activePrepareCancel = nil
                activePrepareToken = nil
                retireSupersededTemporaryAttachments(keeping: nil)
                draft.attachmentURL = jobMeta.zip
                draft.attachmentFingerprint = jobMeta.fingerprint
                draft.attachmentZipSHA256 = jobSHA
                draft.attachmentZipVerified = true
                draft.preparedAttachmentJobKey = jobMeta.key
                displayedDeleteJobState = .keyed(jobMeta.key)
                deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment")
                let live = currentConsentSnapshot(fingerprint: jobMeta.fingerprint, zipSHA256: jobSHA)
                reviewedPackage = ReviewedPackage(url: jobMeta.zip, fingerprint: jobMeta.fingerprint, zipSHA256: jobSHA, selection: live)
                let restoredStatus = Self.restoredStatusMessage(for: jobMeta)
                attachmentInfo.stringValue = draft.documentName + " · " + restoredStatus.text
                submit.isEnabled = !restoredStatus.blocksUpload
                deleteAttachment.isHidden = false
                revealFile.isEnabled = true
                if let consent, !restoredStatus.blocksUpload, matchesSelection(consent, live) {
                    uploadAttachment(jobMeta.zip, expectedZipSHA256: jobSHA, consent: live)
                }
                return
            }
        }
        if let blocked = persistedBlockingMessage() {
            activePrepareCancel?.cancel()
            activePrepareCancel = nil
            activePrepareToken = nil
            pendingConsent = nil
            attachmentInfo.stringValue = draft.documentName + " · " + blocked
            submit.isEnabled = false
            deleteAttachment.isHidden = !hasPersistedJob()
            return
        }
        if draft.requiresDiagnosticsReview {
            status.stringValue = ErrorFeedback.text("Legacy restored report: review diagnostic text before continuing.")
            if consent != nil {
                return
            }
        }
        if isPreparingAttachment {
            if let consent { pendingConsent = consent }
            return
        }
        let incidentID = draft.incident.id
        guard Self.tryAcquireAttachmentPrepareSlot(for: incidentID, registerWaiterIfBusy: deferIfSlotBusy ? self : nil) else {
            if deferIfSlotBusy {
                // Previous or sibling preparation occupies the bounded worker pool: coalesce one
                // rebuild when ANY global or per-incident slot frees (Q16-06, Q19-09).
                pendingPrepareRebuildAfterSlotRelease = true
                attachmentInfo.stringValue = ErrorFeedback.text("Preparing current document…")
                updateSubmitAvailability()
                return
            }
            pendingConsent = nil
            revealFile.isEnabled = false
            let busyMsg = ErrorFeedback.text("Preparing the attachment timed out. You can try again, choose another document, or continue without an attachment.")
            attachmentInfo.stringValue = busyMsg
            setActionableStatusError(busyMsg)
            setEditingEnabled(true)
            updateSubmitAvailability()
            return
        }
        pendingPrepareRebuildAfterSlotRelease = false
        let token = UUID()
        activePrepareCancel?.cancel()
        activePrepareTimeoutWorkItem?.cancel()
        activePrepareTimeoutWorkItem = nil
        let prepareCancel = AttachmentPrepareCancellationToken()
        activePrepareCancel = prepareCancel
        activePrepareToken = token
        pendingConsent = consent
        reviewedPackage = nil
        revealFile.isEnabled = false
        attachmentInfo.stringValue = ErrorFeedback.text("Preparing current document…")
        let prepareTimeout = attachmentPrepareTimeoutForTesting ?? defaultAttachmentPrepareTimeout
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.activePrepareToken == token else { return }
            self.activePrepareTimeoutWorkItem = nil
            prepareCancel.cancel()
            self.activePrepareCancel = nil
            self.activePrepareToken = nil
            self.pendingConsent = nil
            self.reviewedPackage = nil
            self.revealFile.isEnabled = false
            let timeoutMessage = ErrorFeedback.text("Preparing the attachment timed out. You can try again, choose another document, or continue without an attachment.")
            self.attachmentInfo.stringValue = timeoutMessage
            self.setActionableStatusError(timeoutMessage)
            self.setEditingEnabled(true)
            self.updateSubmitAvailability()
        }
        activePrepareTimeoutWorkItem = timeoutWork
        DispatchQueue.main.asyncAfter(deadline: .now() + prepareTimeout, execute: timeoutWork)
        draft.notes = notes.string
        let capturedRevGen = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: draft.incident.id)
        let snapshot = IncidentDraft(draft.incident)
        snapshot.notes = draft.notes
        snapshot.includeDiagnostics = draft.includeDiagnostics
        snapshot.customDiagnostics = draft.customDiagnostics
        snapshot.materialContext = draft.materialContext
        snapshot.attachmentResources = draft.attachmentResources
        snapshot.materialRevision = draft.materialRevision
        let snapshotConsent = currentConsentSnapshot(fingerprint: nil, zipSHA256: nil)
        let snapshotSharePublic = draft.shareAttachment
        let snapshotIncludeDiagnostics = draft.includeDiagnostics
        let snapshotNotes = draft.notes
        let snapshotDocument = draft.materialContext?.document
        let snapshotExistingFP = draft.attachmentFingerprint
        let snapshotRestoredUpload = draft.restoredUpload
        let snapshotExplicitMaterial = draft.explicitMaterialSelection
        let snapshotRequiresDiagReview = draft.requiresDiagnosticsReview
        let snapshotCustomDiagDigest = draft.customDiagnosticsDigest
        let persistedProbeHook = Self.onPersistedJobReadForTesting
        let metadataInspector = currentMetadataInspector()
        let metadataThreadHook = Self.onMetadataInspectThreadForTesting
        let onPrepareWorkerCompletedHook = onPrepareWorkerCompletedForTesting
        Self.attachmentPrepareQueue.async { [weak self] in
            defer {
                onPrepareWorkerCompletedHook?()
                let waitingWindows = Self.releaseAttachmentPrepareSlot(for: incidentID)
                DispatchQueue.main.async { [weak self] in
                    self?.resumeDeferredPrepareAfterSlotRelease()
                    for waiter in waitingWindows where waiter !== self {
                        waiter.resumeDeferredPrepareAfterSlotRelease()
                    }
                }
            }
            if prepareCancel.isCancelled { return }
            // Inspect persisted metadata off-main FIRST so restored/blocked jobs never touch job.json
            // on the main actor or build redundant temporary ZIPs (Q7-22, Q9-17, Q11-15).
            metadataThreadHook?(Thread.isMainThread)
            let latestInspection = metadataInspector(incidentID)
            if prepareCancel.isCancelled { return }
            struct PreparedAttachmentOutput {
                let url: URL
                let fingerprint: String
                let zipSHA256: String
                let adoptedPersistedJob: FeedbackAttachmentJob?
                let isTemporaryFile: Bool
            }
            enum PrepareOutcome {
                case blocked(FeedbackAttachmentJob)
                case ready(PreparedAttachmentOutput)
                case failed(Error)
            }
            var outcome: PrepareOutcome? = nil
            if case .loaded(let jobMeta) = latestInspection {
                let metaStatus = Self.restoredStatusMessage(for: jobMeta)
                let metaMatchesInputs = jobMeta.includeDiagnostics == snapshotIncludeDiagnostics
                    && (jobMeta.sharePublic ?? false) == snapshotSharePublic
                    && (!snapshotIncludeDiagnostics || jobMeta.notes == snapshotNotes)
                    && !snapshotRequiresDiagReview
                    && jobMeta.customDiagnosticsSHA256 == snapshotCustomDiagDigest
                let fpMatches = snapshotExistingFP.map { jobMeta.fingerprint == $0 }
                    ?? (snapshotRestoredUpload && !snapshotExplicitMaterial)
                if metaMatchesInputs, fpMatches, let jobSHA = jobMeta.zipSHA256,
                   FileManager.default.fileExists(atPath: jobMeta.zip.path) {
                    persistedProbeHook?(Thread.isMainThread)
                    if snapshotDocument == nil && snapshotRestoredUpload {
                        // Q35-05: Reuse an intact, verified saved ZIP under the journal lock
                        // without requiring a missing or damaged `document.txt` sidecar to decode.
                        if let verifiedJob = FeedbackAttachmentJob.loadVerifiedReuseMetadata(
                            incidentID,
                            expectedKey: jobMeta.key,
                            expectedRevision: jobMeta.effectiveRevision,
                            expectedFingerprint: jobMeta.fingerprint,
                            expectedSharePublic: snapshotSharePublic,
                            expectedIncludeDiagnostics: snapshotIncludeDiagnostics,
                            expectedNotes: snapshotNotes,
                            expectedCustomDiagnosticsDigest: snapshotCustomDiagDigest,
                            expectedZipSHA256: jobSHA
                        ) {
                            outcome = .ready(PreparedAttachmentOutput(
                                url: verifiedJob.zip,
                                fingerprint: verifiedJob.fingerprint,
                                zipSHA256: jobSHA,
                                adoptedPersistedJob: verifiedJob,
                                isTemporaryFile: false
                            ))
                        }
                    } else if let loaded = try? FeedbackAttachmentJob.load(incidentID),
                       loaded.key == jobMeta.key,
                       loaded.document == snapshotDocument,
                       (loaded.sharePublic ?? false) == snapshotSharePublic,
                       loaded.includeDiagnostics == snapshotIncludeDiagnostics,
                       (!snapshotIncludeDiagnostics || loaded.notes == snapshotNotes),
                       loaded.zipSHA256 == jobSHA,
                       (try? loaded.readVerifiedZIP()) != nil {
                        outcome = .ready(PreparedAttachmentOutput(
                            url: loaded.zip,
                            fingerprint: loaded.fingerprint,
                            zipSHA256: jobSHA,
                            adoptedPersistedJob: loaded,
                            isTemporaryFile: false
                        ))
                    }
                }
                if outcome == nil && metaStatus.blocksUpload {
                    outcome = .blocked(jobMeta)
                }
            }
            if outcome == nil {
                // Q29-22: Never fabricate an empty ZIP when a restored job's source document is
                // genuinely missing on disk and no verified archive exists.
                if snapshot.materialContext?.document == nil {
                    outcome = .failed(CocoaError(.fileReadNoSuchFile))
                } else {
                    let result = Result { try snapshot.prepareDocumentAttachment(shouldCancel: { prepareCancel.isCancelled }) }
                    if prepareCancel.isCancelled {
                        if case .success(let builtURL) = result {
                            try? FileManager.default.removeItem(at: builtURL.deletingLastPathComponent())
                        }
                        return
                    }
                    switch result {
                    case .failure(let error):
                        outcome = .failed(error)
                    case .success(let builtURL):
                        guard let fp = snapshot.attachmentFingerprint, let sha = snapshot.attachmentZipSHA256 else {
                            IncidentDraft.retireTemporaryAttachment(at: builtURL)
                            outcome = .failed(FeedbackAttachmentError.invalid)
                            break
                        }
                        var adopted: PreparedAttachmentOutput? = nil
                        if !prepareCancel.isCancelled,
                           case .loaded(let meta) = latestInspection,
                           meta.fingerprint == fp,
                           (meta.sharePublic ?? false) == snapshotSharePublic,
                           meta.includeDiagnostics == snapshotIncludeDiagnostics,
                           (!snapshotIncludeDiagnostics || meta.notes == snapshotNotes),
                           meta.uncertainDeletionRequestedAt == nil,
                           let persistedSHA = meta.zipSHA256,
                           FileManager.default.fileExists(atPath: meta.zip.path) {
                            persistedProbeHook?(Thread.isMainThread)
                            if let persisted = try? FeedbackAttachmentJob.load(incidentID),
                               persisted.key == meta.key,
                               persisted.fingerprint == fp,
                               (persisted.sharePublic ?? false) == snapshotSharePublic,
                               persisted.includeDiagnostics == snapshotIncludeDiagnostics,
                               (!snapshotIncludeDiagnostics || persisted.notes == snapshotNotes),
                               persisted.document == snapshotDocument,
                               persisted.zipSHA256 == persistedSHA,
                               (try? persisted.readVerifiedZIP()) != nil {
                                IncidentDraft.retireTemporaryAttachment(at: builtURL)
                                adopted = PreparedAttachmentOutput(
                                    url: persisted.zip,
                                    fingerprint: fp,
                                    zipSHA256: persistedSHA,
                                    adoptedPersistedJob: persisted,
                                    isTemporaryFile: false
                                )
                            }
                        }
                        if let adopted {
                            outcome = .ready(adopted)
                        } else {
                            outcome = .ready(PreparedAttachmentOutput(
                                url: builtURL,
                                fingerprint: fp,
                                zipSHA256: sha,
                                adoptedPersistedJob: nil,
                                isTemporaryFile: true
                            ))
                        }
                    }
                }
            }
            guard let finalizedOutcome = outcome else { return }
            if prepareCancel.isCancelled {
                if case .ready(let out) = finalizedOutcome, out.isTemporaryFile {
                    IncidentDraft.retireTemporaryAttachment(at: out.url)
                }
                return
            }
            DispatchQueue.main.async {
                let retireIfTemp: () -> Void = {
                    if case .ready(let out) = finalizedOutcome, out.isTemporaryFile {
                        IncidentDraft.retireTemporaryAttachment(at: out.url)
                    }
                }
                guard let self, !self.isClosed, !prepareCancel.isCancelled, self.activePrepareToken == token else {
                    retireIfTemp()
                    return
                }
                self.activePrepareTimeoutWorkItem?.cancel()
                self.activePrepareTimeoutWorkItem = nil
                self.activePrepareToken = nil
                self.activePrepareCancel = nil
                let requestedConsent = self.pendingConsent
                self.pendingConsent = nil
                guard self.uploadTask == nil else {
                    retireIfTemp()
                    return
                }
                guard FeedbackAttachmentCoordinator.currentRevocationGeneration(for: self.draft.incident.id) == capturedRevGen else {
                    retireIfTemp()
                    return
                }
                self.cachedMetadataInspection = latestInspection
                self.applyDeleteJobBinding(from: latestInspection, forceRebind: false)
                guard self.draft.includeDocument else {
                    retireIfTemp()
                    self.attachmentInfo.stringValue = ErrorFeedback.text("Document excluded."); self.revealFile.isEnabled = false
                    return
                }
                switch finalizedOutcome {
                case .blocked(let blockedJob):
                    let blockedStatus = Self.restoredStatusMessage(for: blockedJob)
                    self.attachmentInfo.stringValue = self.draft.documentName + " · " + blockedStatus.text
                    self.submit.isEnabled = false
                    self.deleteAttachment.isHidden = false
                case .ready(let output):
                    let liveConsent = self.currentConsentSnapshot(
                        fingerprint: output.fingerprint,
                        zipSHA256: output.zipSHA256
                    )
                    let contentChanged = !self.matchesPackageInputs(snapshotConsent, liveConsent)
                    if contentChanged {
                        retireIfTemp()
                        let unchangedConsent: ConsentSnapshot? = requestedConsent.flatMap {
                            self.matchesSelection($0, liveConsent) ? $0 : nil
                        }
                        self.prepareAttachment(consent: unchangedConsent)
                        return
                    }
                    let finalURL = output.url
                    let finalSHA = output.zipSHA256
                    let fp = output.fingerprint
                    if let adoptedJob = output.adoptedPersistedJob {
                        guard self.draft.shareAttachment == snapshotSharePublic else {
                            let unchangedConsent: ConsentSnapshot? = requestedConsent.flatMap {
                                self.matchesSelection($0, liveConsent) ? $0 : nil
                            }
                            self.prepareAttachment(consent: unchangedConsent)
                            return
                        }
                        self.draft.preparedAttachmentJobKey = adoptedJob.key
                        self.displayedDeleteJobState = .keyed(adoptedJob.key)
                        self.deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment")
                        self.deleteAttachment.isHidden = false
                        self.retireSupersededTemporaryAttachments(keeping: nil)
                        let boundLiveConsent = self.currentConsentSnapshot(fingerprint: fp, zipSHA256: finalSHA)
                        self.draft.attachmentURL = finalURL
                        self.draft.attachmentFingerprint = fp
                        self.draft.attachmentZipSHA256 = finalSHA
                        self.draft.attachmentZipVerified = true
                        self.reviewedPackage = ReviewedPackage(url: finalURL, fingerprint: fp, zipSHA256: finalSHA, selection: boundLiveConsent)
                        let restoredStatus = Self.restoredStatusMessage(for: adoptedJob)
                        self.attachmentInfo.stringValue = self.draft.documentName + " · " + restoredStatus.text
                        self.submit.isEnabled = !restoredStatus.blocksUpload
                        self.revealFile.isEnabled = true
                        if let requestedConsent,
                           !restoredStatus.blocksUpload,
                           self.matchesSelection(requestedConsent, boundLiveConsent),
                           self.matchesPackageInputs(snapshotConsent, boundLiveConsent) {
                            self.uploadAttachment(finalURL, expectedZipSHA256: finalSHA, consent: boundLiveConsent, expectedRevocationGeneration: capturedRevGen)
                        }
                        return
                    }
                    self.adoptOwnedTemporaryAttachment(finalURL)
                    let boundLiveConsent = self.currentConsentSnapshot(fingerprint: fp, zipSHA256: finalSHA)
                    let newDigests = snapshot.lastPreparedResourceDigests
                    let resourceBytesChanged = !snapshot.attachmentResources.isEmpty &&
                        self.reviewedResourceDigests != nil &&
                        self.reviewedResourceDigests != newDigests
                    self.reviewedResourceDigests = newDigests
                    self.draft.attachmentURL = finalURL
                    self.draft.attachmentFingerprint = fp
                    self.draft.attachmentZipSHA256 = finalSHA
                    self.draft.attachmentZipVerified = true
                    self.draft.lastPreparedResourceDigests = newDigests
                    // Adopting a newly built local ZIP supersedes any prior uploaded attachment receipt
                    // whose package fingerprint differs, while preserving the old job key for deletion (Q20-01).
                    if self.draft.uploadedAttachmentFingerprint != fp {
                        self.draft.clearUploadedReceipt()
                        self.syncManualCopyFallbackIfVisible()
                    }
                    self.reviewedPackage = ReviewedPackage(url: finalURL, fingerprint: fp, zipSHA256: finalSHA, selection: boundLiveConsent)
                    self.revealFile.isEnabled = true
                    if resourceBytesChanged {
                        // A referenced resource changed on disk while notes/diagnostics were edited:
                        // expose the freshly built ZIP for review and require renewed confirmation (H01).
                        let warning = ErrorFeedback.text("Referenced files changed since review. Review the updated attachment before continuing.")
                        self.attachmentInfo.stringValue = self.draft.documentName + " · " + warning
                        self.status.stringValue = warning
                        return
                    }
                    self.attachmentInfo.stringValue = self.draft.documentName + " · " + ErrorFeedback.text("ZIP ready locally; not uploaded.")
                    if let requestedConsent,
                       self.matchesSelection(requestedConsent, boundLiveConsent),
                       self.matchesPackageInputs(snapshotConsent, boundLiveConsent) {
                        self.uploadAttachment(finalURL, expectedZipSHA256: finalSHA, consent: boundLiveConsent, expectedRevocationGeneration: capturedRevGen)
                    }
                case .failed(let prepareError):
                    self.draft.attachmentURL = nil
                    self.draft.attachmentFingerprint = nil
                    self.draft.attachmentZipSHA256 = nil
                    self.draft.attachmentZipVerified = false
                    self.reviewedPackage = nil
                    // Q33-12: Map package-size, disk-space, linked-resource, local-write, and
                    // missing-source failures separately while preserving the selected document.
                    let failureMessage = Self.attachmentPrepareFailureMessage(
                        for: prepareError,
                        hasCapturedDocument: self.draft.materialContext?.document != nil && !self.draft.restoredSourceDocumentMissing,
                        hasLinkedResources: !self.draft.attachmentResources.isEmpty
                    )
                    self.attachmentInfo.stringValue = failureMessage
                    self.revealFile.isEnabled = false
                    self.updateSubmitAvailability()
                }
            }
        }
    }

    /// Maps attachment preparation errors distinctly by failure stage so size overflow, disk space,
    /// linked-resource errors, and local ZIP write errors never misreport an available captured
    /// document as "Current document unavailable" (Q33-12).
    private static func attachmentPrepareFailureMessage(
        for error: Error,
        hasCapturedDocument: Bool,
        hasLinkedResources: Bool
    ) -> String {
        if !hasCapturedDocument {
            return ErrorFeedback.text("Current document unavailable. Choose a document or uncheck its attachment to continue.")
        }
        let nsError = error as NSError
        let isSizeOverflow = (error as? CocoaError)?.code == .fileReadTooLarge
            || (error as? FeedbackAttachmentError) == .tooLarge
            || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadTooLargeError)
        if isSizeOverflow {
            return ErrorFeedback.text("The attachment package exceeds the 20 MB limit. Shorten the notes, exclude diagnostics, or uncheck the attachment to continue.")
        }
        let isOutOfSpace = (error as? CocoaError)?.code == .fileWriteOutOfSpace
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC))
            || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError)
        if isOutOfSpace {
            return ErrorFeedback.text("Not enough local disk space to prepare the attachment. Free up space and retry, or uncheck the attachment to continue.")
        }
        let isReadResourceError = (error as? CocoaError)?.code == .fileReadNoPermission
            || (error as? CocoaError)?.code == .fileReadNoSuchFile
            || (nsError.domain == NSPOSIXErrorDomain && [Int(ENOENT), Int(EACCES), Int(EPERM), Int(ELOOP), Int(ENOTDIR)].contains(nsError.code))
        if hasLinkedResources && isReadResourceError {
            return ErrorFeedback.text("A selected linked resource file could not be read. Reselect or remove unavailable resources, or uncheck the attachment to continue.")
        }
        return ErrorFeedback.text("Could not prepare the attachment locally. Retry, or uncheck the attachment to continue.")
    }

    /// Verifies that the reviewed immutable ZIP still hashes to its captured digest AND that no
    /// referenced resource on disk has changed since review. Runs on a bounded worker with a visible
    /// busy state, cancellation flag, and logical deadline so a stalled filesystem never leaves
    /// Continue silently unresponsive (Q15-11).
    private func verifyReviewedPackageAndUpload(_ reviewed: ReviewedPackage, consent: ConsentSnapshot) {
        guard uploadTask == nil, !verifyingReviewedResources else { return }
        let incidentID = draft.incident.id
        guard Self.tryAcquireAttachmentVerifySlot(for: incidentID) else {
            let busyMsg = ErrorFeedback.text("Preparing the attachment timed out. You can try again, choose another document, or continue without an attachment.")
            attachmentInfo.stringValue = busyMsg
            setActionableStatusError(busyMsg)
            updateSubmitAvailability()
            return
        }
        cancelActiveVerify()
        let verifyToken = UUID()
        let verifyCancel = AttachmentPrepareCancellationToken()
        activeVerifyToken = verifyToken
        activeVerifyCancel = verifyCancel
        let capturedRevGen = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incidentID)
        let beforeCompleteHook = beforeVerifyCompleteForTesting
        let onMainCompletedHook = onVerifyMainPathCompletedForTesting

        let busyMsg = ErrorFeedback.text("Preparing current document…")
        attachmentInfo.stringValue = busyMsg
        status.stringValue = busyMsg
        updateSubmitAvailability()

        let verifyTimeout = attachmentVerifyTimeoutForTesting ?? defaultAttachmentPrepareTimeout
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, self.activeVerifyToken == verifyToken else { return }
            self.activeVerifyTimeoutWorkItem = nil
            verifyCancel.cancel()
            self.activeVerifyCancel = nil
            self.activeVerifyToken = nil
            let timeoutMessage = ErrorFeedback.text("Preparing the attachment timed out. You can try again, choose another document, or continue without an attachment.")
            self.attachmentInfo.stringValue = timeoutMessage
            self.setActionableStatusError(timeoutMessage)
            self.setEditingEnabled(true)
            self.updateSubmitAvailability()
        }
        activeVerifyTimeoutWorkItem = timeoutWork
        DispatchQueue.main.asyncAfter(deadline: .now() + verifyTimeout, execute: timeoutWork)

        let snapshot = IncidentDraft(draft.incident)
        snapshot.notes = consent.notes
        snapshot.includeDiagnostics = consent.includeDiagnostics
        snapshot.customDiagnostics = consent.customDiagnostics
        snapshot.materialContext = draft.materialContext
        snapshot.attachmentResources = consent.resources
        snapshot.materialRevision = consent.materialRevision

        let hasExternalResources = !consent.resources.isEmpty
        let metadataInspector = currentMetadataInspector()
        let metadataThreadHook = Self.onMetadataInspectThreadForTesting
        Self.attachmentVerifyQueue.async { [weak self] in
            defer { Self.releaseAttachmentVerifySlot(for: incidentID) }
            let isCancelled: () -> Bool = { verifyCancel.isCancelled }
            // 1. Verify the exact reviewed immutable ZIP bytes on disk still match their captured SHA-256.
            let reviewedBytesMatch: Bool = {
                guard !isCancelled() else { return false }
                guard let data = try? BoundedFileReader.read(
                    reviewed.url,
                    maxBytes: FeedbackAttachmentJob.maxArchiveBytes,
                    rejectSymlink: true,
                    shouldCancel: isCancelled
                ) else {
                    return false
                }
                return FeedbackAttachmentClient.digest(data) == reviewed.zipSHA256
            }()
            var persistedIsStaged = false
            if !isCancelled() && !reviewedBytesMatch {
                metadataThreadHook?(Thread.isMainThread)
                if case .loaded(let meta) = metadataInspector(incidentID), meta.displayUploadState == .staged {
                    persistedIsStaged = true
                }
            }

            // 2. If referenced disk resources were attached, verify their current on-disk contents match the reviewed fingerprint.
            var rebuiltDraft: IncidentDraft? = nil
            var resourcesChanged = false
            var resourceUnavailable = false
            if !isCancelled() && hasExternalResources {
                do {
                    let pkg = try FeedbackReproduction.prepare(
                        source: snapshot.materialContext?.document ?? "",
                        mode: snapshot.materialContext?.mode ?? "document",
                        diagnostics: snapshot.includeDiagnostics ? snapshot.report : "",
                        incident: snapshot.incident.id,
                        originalURL: snapshot.materialContext?.originalURL,
                        resources: snapshot.attachmentResources,
                        provenance: snapshot.materialContext?.provenance ?? "unknown",
                        sourceFormat: snapshot.materialContext?.sourceFormat ?? FeedbackDocumentFormat.infer(from: snapshot.materialContext?.originalURL, displayName: snapshot.materialContext?.displayName),
                        windowScope: snapshot.materialContext?.windowScope ?? .full,
                        startLineOffset: snapshot.materialContext?.startLineOffset ?? 0,
                        startLineUnknown: snapshot.materialContext?.startLineUnknown ?? false,
                        shouldCancel: isCancelled
                    )
                    let currentFingerprint = IncidentDraft.packageFingerprint(pkg)
                    if !isCancelled() && currentFingerprint != reviewed.fingerprint {
                        resourcesChanged = true
                        // Prepare a fresh immutable ZIP for the user to inspect before reconfirming.
                        if (try? snapshot.prepareDocumentAttachment(shouldCancel: isCancelled)) != nil {
                            rebuiltDraft = snapshot
                        }
                    }
                } catch is CancellationError {
                    // Cancelled by timeout or user edit; do not mark resource unavailable.
                } catch {
                    if !isCancelled() {
                        resourceUnavailable = true
                    }
                }
            }

            beforeCompleteHook?()

            let rebuiltTempURL = rebuiltDraft?.attachmentURL
            DispatchQueue.main.async {
                // Guarantee any newly built temporary ZIP directory is retired if the window closed
                // or the check was superseded before adoption (Q9-23).
                var adoptedRebuiltURL = false
                defer {
                    if !adoptedRebuiltURL, let tempURL = rebuiltTempURL {
                        IncidentDraft.retireTemporaryAttachment(at: tempURL)
                    }
                    onMainCompletedHook?()
                }
                guard let self, !self.isClosed else { return }
                guard self.activeVerifyToken == verifyToken, !verifyCancel.isCancelled else { return }
                self.activeVerifyTimeoutWorkItem?.cancel()
                self.activeVerifyTimeoutWorkItem = nil
                self.activeVerifyCancel = nil
                self.activeVerifyToken = nil
                self.updateSubmitAvailability()
                guard self.uploadTask == nil else { return }
                // Abort if Delete ran in this window or in My Feedback while verification was running (H03).
                guard FeedbackAttachmentCoordinator.currentRevocationGeneration(for: self.draft.incident.id) == capturedRevGen else {
                    return
                }
                let live = self.currentConsentSnapshot(fingerprint: reviewed.fingerprint, zipSHA256: reviewed.zipSHA256)
                guard self.matchesSelection(consent, live) else {
                    // Selection changed (e.g., sharing visibility) while verifying: clear the
                    // temporary busy strings and keep the reviewed ZIP reachable without uploading (Q25-10).
                    self.restoreReviewedReadyStateAfterCancelledVerify()
                    return
                }

                if resourcesChanged {
                    self.pendingConsent = nil
                    if let rebuilt = rebuiltDraft,
                       let newURL = rebuilt.attachmentURL,
                       let newFP = rebuilt.attachmentFingerprint,
                       let newSHA = rebuilt.attachmentZipSHA256 {
                        adoptedRebuiltURL = true
                        self.adoptOwnedTemporaryAttachment(newURL)
                        self.reviewedResourceDigests = rebuilt.lastPreparedResourceDigests
                        self.draft.attachmentURL = newURL
                        self.draft.attachmentFingerprint = newFP
                        self.draft.attachmentZipSHA256 = newSHA
                        self.draft.attachmentZipVerified = true
                        self.draft.lastPreparedResourceDigests = rebuilt.lastPreparedResourceDigests
                        if self.draft.uploadedAttachmentFingerprint != newFP {
                            self.draft.clearUploadedReceipt()
                        }
                        let updatedSelection = self.currentConsentSnapshot(fingerprint: newFP, zipSHA256: newSHA)
                        self.reviewedPackage = ReviewedPackage(url: newURL, fingerprint: newFP, zipSHA256: newSHA, selection: updatedSelection)
                        self.revealFile.isEnabled = true
                        self.attachmentInfo.stringValue = self.draft.documentName + " · " + ErrorFeedback.text("Referenced files changed since review. Review the updated attachment before continuing.")
                    } else {
                        self.retireSupersededTemporaryAttachments(keeping: nil)
                        self.draft.attachmentURL = nil
                        self.draft.attachmentFingerprint = nil
                        self.draft.attachmentZipSHA256 = nil
                        self.draft.attachmentZipVerified = false
                        self.reviewedPackage = nil
                        self.revealFile.isEnabled = false
                        self.attachmentInfo.stringValue = ErrorFeedback.text("Referenced files changed since review. Review the updated attachment before continuing.")
                    }
                    self.setActionableStatusError(ErrorFeedback.text("Referenced files changed since review. Review the updated attachment before continuing."))
                    return
                }

                if resourceUnavailable {
                    // Q30-15: Linked resource read failure keeps the source document intact, clears
                    // the busy status banner, and tells the user to reselect or exclude the missing resource.
                    self.pendingConsent = nil
                    self.reviewedPackage = nil
                    self.retireSupersededTemporaryAttachments(keeping: nil)
                    self.draft.attachmentURL = nil
                    self.draft.attachmentFingerprint = nil
                    self.draft.attachmentZipSHA256 = nil
                    self.draft.attachmentZipVerified = false
                    self.revealFile.isEnabled = false
                    let resourceMsg = ErrorFeedback.text("A selected linked resource file could not be read. Reselect or remove unavailable resources, or uncheck the attachment to continue.")
                    self.attachmentInfo.stringValue = self.draft.documentName + " · " + resourceMsg
                    self.setActionableStatusError(resourceMsg)
                    return
                }

                if !reviewedBytesMatch {
                    // Reviewed ZIP was deleted or altered on disk; clear unverified metadata so
                    // prepareAttachment() rebuilds cleanly instead of looping back to the broken file (Q8-08).
                    self.pendingConsent = nil
                    self.reviewedPackage = nil
                    self.retireSupersededTemporaryAttachments(keeping: nil)
                    self.draft.attachmentURL = nil
                    self.draft.attachmentZipSHA256 = nil
                    self.draft.attachmentZipVerified = false
                    if persistedIsStaged {
                        self.draft.restoredUpload = false
                        self.draft.attachmentFingerprint = nil
                    }
                    self.setActionableStatusError(ErrorFeedback.text("The attachment package does not match the reviewed file. Delete it or prepare it again before continuing."))
                    self.prepareAttachment()
                    return
                }

                self.uploadAttachment(reviewed.url, expectedZipSHA256: reviewed.zipSHA256, consent: live, expectedRevocationGeneration: capturedRevGen)
            }
        }
    }

    private func uploadAttachment(_ url: URL, expectedZipSHA256: String, consent: ConsentSnapshot, expectedRevocationGeneration: UInt64? = nil) {
        onUploadStartForTesting?()
        guard uploadTask == nil else { return }
        guard !hasUnsyncedDisplayedControls else {
            refreshFromDraft(invalidateConsent: true, failed: false)
            return
        }
        if let expectedRevGen = expectedRevocationGeneration,
           FeedbackAttachmentCoordinator.currentRevocationGeneration(for: draft.incident.id) != expectedRevGen {
            return
        }
        guard matchesSelection(consent, currentConsentSnapshot()) else { return }
        draft.notes = consent.notes
        let capturedMaterialRevision = draft.materialRevision
        let capturedRevGen = expectedRevocationGeneration ?? FeedbackAttachmentCoordinator.currentRevocationGeneration(for: draft.incident.id)
        let prepareSnapshot = IncidentDraft(draft.incident)
        prepareSnapshot.notes = consent.notes
        prepareSnapshot.includeDiagnostics = consent.includeDiagnostics
        prepareSnapshot.customDiagnostics = consent.customDiagnostics
        prepareSnapshot.materialContext = draft.materialContext
        prepareSnapshot.includeDocument = consent.includeDocument
        prepareSnapshot.shareAttachment = consent.shareAttachment
        prepareSnapshot.attachmentResources = consent.resources
        prepareSnapshot.attachmentFingerprint = consent.fingerprint ?? draft.attachmentFingerprint
        prepareSnapshot.attachmentZipSHA256 = expectedZipSHA256
        prepareSnapshot.restoredSourceDocumentMissing = draft.restoredSourceDocumentMissing
        prepareSnapshot.preparedAttachmentJobKey = draft.preparedAttachmentJobKey
        prepareSnapshot.materialRevision = capturedMaterialRevision

        pendingConsent = nil
        setEditingEnabled(false)
        // Display local preparation status while acquiring journal lock & staging; switch to
        // network upload status only once local staging succeeds and upload begins (Q16-07).
        attachmentInfo.stringValue = ErrorFeedback.text("Preparing current document…")
        let client = self.attachmentClient()
        let sharePublic = consent.shareAttachment
        let threadProbe = onPrepareThreadForTesting
        let journalTimeout = attachmentJournalPrepareTimeoutForTesting ?? defaultAttachmentPrepareTimeout

        uploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.uploadTask = nil
                self.setEditingEnabled(true)
                self.updateSubmitAvailability()
                self.applyQueuedRefreshIfNeeded()
            }

            // Serialize FeedbackAttachmentJob.prepare with revoke/upload per incident inside
            // FeedbackAttachmentCoordinator under a bounded deadline and check revocation
            // generation before publishing (H6-07, S5-28, Q16-07).
            let preparedJob: FeedbackAttachmentJob
            do {
                preparedJob = try await FeedbackAttachmentCoordinator.shared.prepare(
                    prepareSnapshot,
                    zip: url,
                    expectedZipSHA256: expectedZipSHA256,
                    expectedRevocationGeneration: capturedRevGen,
                    timeout: journalTimeout,
                    onWorkerThread: threadProbe
                )
            } catch is CancellationError {
                return
            } catch FeedbackAttachmentError.timedOut {
                guard !self.isClosed else { return }
                self.manageAttachmentsButton.isHidden = true
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
                let timeoutMsg = ErrorFeedback.text("Preparing the attachment timed out. You can try again, choose another document, or continue without an attachment.")
                self.refreshAttachmentInfoFromPersistedState(fallback: timeoutMsg)
                self.setActionableStatusError(timeoutMsg)
                return
            } catch FeedbackAttachmentError.capacityReached {
                guard !self.isClosed else { return }
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
                self.manageAttachmentsButton.isHidden = false
                let capacityMsg = ErrorFeedback.text("The attachment storage limit (100 saved attachments) has been reached. Open My Feedback to delete an older attachment, then try again, or exclude the file to continue.")
                self.refreshAttachmentInfoFromPersistedState(fallback: capacityMsg)
                self.setActionableStatusError(capacityMsg)
                return
            } catch FeedbackAttachmentError.tooLarge {
                guard !self.isClosed else { return }
                self.manageAttachmentsButton.isHidden = true
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
                let tooLargeMsg = ErrorFeedback.text("The report notes or attachment metadata exceed the local metadata limit. Shorten the notes or uncheck the attachment to continue.")
                self.refreshAttachmentInfoFromPersistedState(fallback: tooLargeMsg)
                self.setActionableStatusError(tooLargeMsg)
                return
            } catch FeedbackAttachmentError.tampered {
                guard !self.isClosed else { return }
                self.manageAttachmentsButton.isHidden = true
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
                self.refreshAttachmentInfoFromPersistedState(fallback: ErrorFeedback.text("The attachment package does not match the reviewed file. Delete it or prepare it again before continuing."))
                self.setActionableStatusError(ErrorFeedback.text("The attachment package does not match the reviewed file. Delete it or prepare it again before continuing."))
                return
            } catch FeedbackAttachmentError.existingJobConflict {
                guard !self.isClosed else { return }
                self.manageAttachmentsButton.isHidden = true
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
                let conflictMsg = ErrorFeedback.text("Could not prepare upload. Delete the previous uploaded attachment before changing it, or exclude the file to continue.")
                self.refreshAttachmentInfoFromPersistedState(fallback: conflictMsg)
                self.setActionableStatusError(conflictMsg)
                return
            } catch {
                guard !self.isClosed else { return }
                self.manageAttachmentsButton.isHidden = true
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
                let nsErr = error as NSError
                let isOutOfSpace = (nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileWriteOutOfSpaceError)
                    || (nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(ENOSPC))
                let prepMsg: String
                if isOutOfSpace {
                    // H30-11: Distinguish local disk-space / staging I/O failures from prior-job conflicts.
                    prepMsg = ErrorFeedback.text("Not enough local disk space to prepare the attachment. Free up space and retry, or uncheck the attachment to continue.")
                } else if self.hasPersistedJob() && (error as? FeedbackAttachmentError) == .busy {
                    prepMsg = ErrorFeedback.text("Could not prepare upload. Delete the previous uploaded attachment before changing it, or exclude the file to continue.")
                } else {
                    prepMsg = ErrorFeedback.text("Could not prepare the attachment locally. Retry, or uncheck the attachment to continue.")
                }
                self.refreshAttachmentInfoFromPersistedState(fallback: prepMsg)
                self.setActionableStatusError(prepMsg)
                return
            }
            self.manageAttachmentsButton.isHidden = true

            guard !self.isClosed, !Task.isCancelled else { return }
            guard self.displayedMaterialRevision == capturedMaterialRevision,
                  self.draft.materialRevision == capturedMaterialRevision,
                  FeedbackAttachmentCoordinator.currentRevocationGeneration(for: self.draft.incident.id) == capturedRevGen,
                  self.matchesSelection(consent, self.currentConsentSnapshot()) else {
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
                self.refreshAttachmentInfoFromPersistedState()
                return
            }
            guard let expectedSHA = preparedJob.zipSHA256,
                  expectedSHA == expectedZipSHA256,
                  (preparedJob.sharePublic ?? false) == consent.shareAttachment,
                  preparedJob.includeDiagnostics == consent.includeDiagnostics,
                  preparedJob.document == (consent.document ?? "") else {
                self.deleteAttachment.isHidden = !self.hasPersistedJob()
                self.refreshAttachmentInfoFromPersistedState(fallback: ErrorFeedback.text("Could not prepare upload. Delete the previous uploaded attachment before changing it, or exclude the file to continue."))
                self.setActionableStatusError(ErrorFeedback.text("Could not prepare upload. Delete the previous uploaded attachment before changing it, or exclude the file to continue."))
                return
            }

            let key = preparedJob.key
            let incidentID = preparedJob.incident.id
            self.draft.preparedAttachmentJobKey = key
            self.displayedDeleteJobState = .keyed(key)
            self.deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment")
            self.deleteAttachment.isHidden = false
            self.attachmentInfo.stringValue = ErrorFeedback.text("Uploading and verifying attachment…")

            let allowReplacement = self.allowReplacementUploadAfterExpiry
            do {
                let receipt = try await FeedbackAttachmentCoordinator.shared.upload(
                    incident: incidentID,
                    expectedKey: key,
                    expectedSHA256: expectedSHA,
                    sharePublic: sharePublic,
                    client: client,
                    allowReplacementUpload: allowReplacement
                )
                self.allowReplacementUploadAfterExpiry = false
                guard !self.isClosed, !Task.isCancelled else { return }
                // Re-verify incident identity, key, revocation generation, and persisted metadata OFF MainActor
                // after awaiting upload so a concurrent Delete from My Feedback can never open the browser
                // or copy/save a revoked receipt reference (S2-03, Q11-15).
                let postUploadInspection = await self.inspectMetadataOffMain(incidentID)
                guard !self.isClosed, !Task.isCancelled else { return }
                self.cachedMetadataInspection = postUploadInspection
                let isPostUploadTransientReadError: Bool
                if case .transientIOError = postUploadInspection {
                    isPostUploadTransientReadError = true
                } else {
                    isPostUploadTransientReadError = false
                }
                self.applyDeleteJobBinding(from: postUploadInspection, forceRebind: isPostUploadTransientReadError)
                // QS-05: Require confirmed `.uploaded` state, no pending deletion or receipt-ID
                // conflict, matching archive digest, and exact matching persisted receipt before
                // announcing success or exporting the link/reference to GitHub.
                let persistedReceiptMatches: Bool
                if case .loaded(let liveMeta) = postUploadInspection,
                   liveMeta.key == key,
                   liveMeta.effectiveUploadState == .uploaded,
                   liveMeta.receiptIDConflictDetected != true,
                   liveMeta.uncertainDeletionRequestedAt == nil,
                   liveMeta.zipSHA256 == expectedSHA,
                   let liveReceipt = liveMeta.receipt,
                   liveReceipt.id == receipt.id,
                   liveReceipt.visibility == receipt.visibility,
                   liveReceipt.sha256 == receipt.sha256,
                   liveReceipt.url == receipt.url,
                   liveReceipt.reference == receipt.reference,
                   ((sharePublic && liveReceipt.visibility == "public") || (!sharePublic && liveReceipt.visibility == "private")) {
                    persistedReceiptMatches = true
                } else {
                    persistedReceiptMatches = false
                }
                guard self.displayedMaterialRevision == capturedMaterialRevision,
                      self.draft.materialRevision == capturedMaterialRevision,
                      self.draft.preparedAttachmentJobKey == key,
                      FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incidentID) == capturedRevGen,
                      persistedReceiptMatches else {
                    self.draft.clearUploadedReceipt()
                    if isPostUploadTransientReadError {
                        // Q30-03: Never leave busy upload text stuck after a post-upload metadata
                        // read timeout; explain that the upload was accepted and offer Retry Reading Attachment.
                        let retryMsg = ErrorFeedback.text("Attachment uploaded, but the local record could not be verified in time. Click Retry Reading Attachment to check status before continuing.")
                        self.attachmentInfo.stringValue = self.draft.documentName + " · " + retryMsg
                        self.setActionableStatusError(retryMsg)
                    } else {
                        self.refreshAttachmentInfoFromPersistedState()
                    }
                    return
                }
                let live = self.currentConsentSnapshot(fingerprint: preparedJob.fingerprint, zipSHA256: expectedSHA)
                guard self.matchesSelection(consent, live),
                      live.includeDocument else {
                    self.refreshAttachmentInfoFromPersistedState()
                    self.setActionableStatusError(ErrorFeedback.text("Attachment uploaded. Your edits changed; delete the uploaded attachment before replacing it, or continue without a file."))
                    return
                }
                self.draft.attachmentURL = preparedJob.zip
                self.draft.attachmentFingerprint = preparedJob.fingerprint
                self.draft.attachmentZipSHA256 = expectedSHA
                self.draft.preparedAttachmentJobKey = key
                self.displayedDeleteJobState = .keyed(key)
                self.deleteAttachment.title = ErrorFeedback.text("Delete Uploaded Attachment")
                self.reviewedPackage = ReviewedPackage(url: preparedJob.zip, fingerprint: preparedJob.fingerprint, zipSHA256: expectedSHA, selection: live)
                self.draft.uploadedAttachment = receipt.visibility == "public" && sharePublic ? receipt.url : nil
                self.draft.uploadedAttachmentReference = receipt.visibility == "private" ? receipt.reference : nil
                self.draft.uploadedAttachmentFingerprint = preparedJob.fingerprint
                self.draft.uploadedAttachmentVisibility = receipt.visibility
                self.draft.uploadedAttachmentRevocationGeneration = capturedRevGen
                self.syncManualCopyFallbackIfVisible()
                self.attachmentInfo.stringValue = ErrorFeedback.text(receipt.visibility == "private" ? "Attachment submitted privately; maintainers retrieve it through audited access, and host administrators have storage access." : "Attachment uploaded and download verified.")
                self.openFeedback(self.draft)
            } catch FeedbackAttachmentError.existingReceiptMissing {
                guard !self.isClosed else { return }
                self.allowReplacementUploadAfterExpiry = true
                self.draft.clearUploadedReceipt()
                let postExpiryInspection = await self.inspectMetadataOffMain(incidentID)
                guard !self.isClosed else { return }
                self.cachedMetadataInspection = postExpiryInspection
                self.applyDeleteJobBinding(from: postExpiryInspection, forceRebind: false)
                let expiryMsg = ErrorFeedback.text("The previously saved attachment upload is no longer available on the server. Click Continue to upload a fresh copy, or uncheck the attachment to continue without it.")
                self.refreshAttachmentInfoFromPersistedState(fallback: expiryMsg)
                self.setActionableStatusError(expiryMsg)
            } catch FeedbackAttachmentError.existingReceiptMismatch {
                guard !self.isClosed else { return }
                // Q29-02: Server returned HTTP 200 with a different object ID for this upload key.
                // Do NOT allow local-only discard or blind replacement: retain the updated `.uncertain`
                // record so Delete reconciles with the server copy and inform the user clearly.
                self.allowReplacementUploadAfterExpiry = false
                self.draft.clearUploadedReceipt()
                let postConflictInspection = await self.inspectMetadataOffMain(incidentID)
                guard !self.isClosed else { return }
                self.cachedMetadataInspection = postConflictInspection
                self.applyDeleteJobBinding(from: postConflictInspection, forceRebind: true)
                let conflictMsg = ErrorFeedback.text("A different uploaded attachment already exists on the server for this report. Delete the uploaded attachment before retrying, or uncheck the attachment to continue.")
                self.refreshAttachmentInfoFromPersistedState(fallback: conflictMsg)
                self.setActionableStatusError(conflictMsg)
            } catch FeedbackAttachmentError.tooLarge {
                guard !self.isClosed else { return }
                let postFailureInspection = await self.inspectMetadataOffMain(incidentID)
                guard !self.isClosed else { return }
                self.cachedMetadataInspection = postFailureInspection
                self.applyDeleteJobBinding(from: postFailureInspection, forceRebind: false)
                let tooLargeMsg = ErrorFeedback.text("The report notes or attachment metadata exceed the local metadata limit. Shorten the notes or uncheck the attachment to continue.")
                self.refreshAttachmentInfoFromPersistedState(fallback: tooLargeMsg)
                self.setActionableStatusError(tooLargeMsg)
            } catch FeedbackAttachmentError.tampered {
                guard !self.isClosed else { return }
                let postFailureInspection = await self.inspectMetadataOffMain(incidentID)
                guard !self.isClosed else { return }
                self.cachedMetadataInspection = postFailureInspection
                self.applyDeleteJobBinding(from: postFailureInspection, forceRebind: false)
                self.refreshAttachmentInfoFromPersistedState(fallback: ErrorFeedback.text("The attachment package does not match the reviewed file. Delete it or prepare it again before continuing."))
                self.setActionableStatusError(ErrorFeedback.text("The attachment package does not match the reviewed file. Delete it or prepare it again before continuing."))
            } catch {
                guard !self.isClosed else { return }
                // Synchronize cached metadata off-main BEFORE refreshing attachmentInfo so it reflects
                // the fresh persisted state (e.g. .uncertain) instead of stale pre-upload .staged metadata (H5-10, Q11-15).
                let postFailureInspection = await self.inspectMetadataOffMain(incidentID)
                guard !self.isClosed else { return }
                self.cachedMetadataInspection = postFailureInspection
                self.applyDeleteJobBinding(from: postFailureInspection, forceRebind: false)
                self.refreshAttachmentInfoFromPersistedState(fallback: ErrorFeedback.text("Attachment upload or verification failed. Your draft is saved. Retry, or uncheck the attachment to continue."))
                self.setActionableStatusError(ErrorFeedback.text("Attachment upload or verification failed. Your draft is saved. Retry, or uncheck the attachment to continue."))
            }
        }
    }

    private func confirmLocalDiscardOfCorruptJournal() -> Bool {
        if let hook = confirmCorruptLocalDiscardForTesting { return hook() }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = ErrorFeedback.text("Discard Damaged Local Attachment Record?")
        alert.informativeText = ErrorFeedback.text("This local upload record is damaged and cannot be used to delete any file already uploaded to the server. Any previously uploaded file may remain available remotely. Discard the damaged local record anyway?")
        alert.addButton(withTitle: ErrorFeedback.text("Discard Local Record"))
        alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc private func revokeAttachment() {
        guard uploadTask == nil else { return }
        let incidentID = draft.incident.id
        // Dispatch strictly on the displayed delete-button state (`displayedDeleteJobState`).
        // Never fall back to `draft.preparedAttachmentJobKey` when the button is labeled as a
        // read-only metadata retry or damaged-record discard, or a timeout could delete a restored
        // attachment on a Retry click (H5-09, H6-06, H10-01, Q11-15, Q23-01).
        switch displayedDeleteJobState {
        case .none:
            scheduleMetadataRefresh(forceRebindDeleteTarget: true)
            return
        case .transientReadFailure:
            // Re-read metadata off-main WITHOUT deleting the folder so transient permission/I/O
            // outages never destroy the only server deletion capability (H10-01, Q11-15, Q23-01).
            setEditingEnabled(false)
            scheduleMetadataRefresh(forceRebindDeleteTarget: true) { [weak self] _ in
                guard let self, !self.isClosed else { return }
                self.setEditingEnabled(true)
                self.refreshAttachmentInfoFromPersistedState()
                switch self.displayedDeleteJobState {
                case .keyed:
                    self.setDeleteActionableStatusError(ErrorFeedback.text("Attachment record is readable again. Review and click Delete Uploaded Attachment to remove it."))
                case .transientReadFailure:
                    self.setDeleteActionableStatusError(ErrorFeedback.text("Could not read attachment metadata. Local deletion record was preserved; check permissions and retry."))
                case .corruptJournal:
                    self.setDeleteActionableStatusError(ErrorFeedback.text("Local attachment record is damaged and cannot delete remote uploads. Click again to discard locally."))
                case .none:
                    self.clearDeleteStatusErrorIfCurrent()
                }
                self.updateSubmitAvailability()
            }
            return
        case .corruptJournal:
            // Re-inspect off-main right before discarding: if readable or transiently unreadable, never delete blindly!
            setEditingEnabled(false)
            scheduleMetadataRefresh(forceRebindDeleteTarget: true) { [weak self] inspection in
                guard let self, !self.isClosed else { return }
                self.setEditingEnabled(true)
                switch inspection {
                case .loaded:
                    self.refreshAttachmentInfoFromPersistedState()
                    self.setDeleteActionableStatusError(ErrorFeedback.text("Referenced files changed since review. Review the updated attachment before continuing."))
                case .absent:
                    self.refreshAttachmentInfoFromPersistedState()
                    self.clearDeleteStatusErrorIfCurrent()
                case .transientIOError:
                    self.setDeleteActionableStatusError(ErrorFeedback.text("Could not read attachment metadata. Local deletion record was preserved; check permissions and retry."))
                case .corruptJournal:
                    guard self.confirmLocalDiscardOfCorruptJournal() else { return }
                    self.startRevokeTask(incidentID: incidentID, targetKey: nil, discardCorruptOnly: true)
                }
            }
            return
        case .keyed(let targetKey):
            startRevokeTask(incidentID: incidentID, targetKey: targetKey, discardCorruptOnly: false)
        }
    }

    private func startRevokeTask(incidentID: UUID, targetKey: String?, discardCorruptOnly: Bool) {
        // Invalidate any in-flight preparation/verification AND retire any active document replacement
        // BEFORE Delete begins so an in-flight replacement reader cannot leave the editor disabled (H03, Q7-20).
        activeDocumentReplaceToken = nil
        invalidateInFlightAttachmentWork()
        setEditingEnabled(false)
        let client = self.attachmentClient()
        uploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.uploadTask = nil
                self.setEditingEnabled(true)
                self.updateSubmitAvailability()
                self.applyQueuedRefreshIfNeeded()
            }
            do {
                let outcome: FeedbackAttachmentRevokeOutcome
                if discardCorruptOnly {
                    outcome = try await FeedbackAttachmentCoordinator.shared.discardCorruptLocalJob(incident: incidentID)
                } else {
                    outcome = try await FeedbackAttachmentCoordinator.shared.revoke(
                        incident: incidentID,
                        expectedKey: targetKey,
                        client: client
                    )
                }
                self.lastObservedRevocationGeneration = FeedbackAttachmentCoordinator.currentRevocationGeneration(for: incidentID)
                switch outcome {
                case .localDiscarded:
                    self.draft.uploadedAttachment = nil
                    self.draft.uploadedAttachmentReference = nil
                    self.draft.restoredUpload = false
                    self.cachedMetadataInspection = .absent
                    self.displayedDeleteJobState = .none
                    self.invalidateInFlightAttachmentWork()
                    self.deleteAttachment.isHidden = true
                    self.attachmentInfo.stringValue = ErrorFeedback.text("Local attachment draft discarded.")
                    self.clearDeleteStatusErrorIfCurrent()
                    self.syncManualCopyFallbackIfVisible()
                case .keyMismatch:
                    // Another process replaced the job with a new key; rebind off-main and require renewed review (H5-09, H9-32, Q11-15).
                    let fresh = await self.inspectMetadataOffMain(incidentID)
                    guard !self.isClosed else { return }
                    self.cachedMetadataInspection = fresh
                    self.applyDeleteJobBinding(from: fresh, forceRebind: true)
                    self.refreshAttachmentInfoFromPersistedState()
                    self.setDeleteActionableStatusError(ErrorFeedback.text("Attachment changed since review. Review the updated attachment before deleting."))
                case .notFound:
                    // H30-04: Missing local record proves only local absence — never claim the
                    // local draft was discarded or that a remote upload was removed! Match My Feedback's
                    // honest unconfirmed-remote guidance and expose Open My Feedback for refresh/follow-up.
                    let savedReference = self.draft.uploadedAttachmentReference
                        ?? (self.cachedMetadataInspection.flatMap { inspection -> String? in
                            if case .loaded(let meta) = inspection { return meta.receipt?.reference }
                            return nil
                        })
                    self.draft.uploadedAttachment = nil
                    self.draft.uploadedAttachmentReference = nil
                    self.draft.restoredUpload = false
                    self.cachedMetadataInspection = .absent
                    self.displayedDeleteJobState = .none
                    self.invalidateInFlightAttachmentWork()
                    self.deleteAttachment.isHidden = true
                    self.manageAttachmentsButton.isHidden = false
                    let missingMsg = ErrorFeedback.text("Local attachment record was already missing. Remote upload status could not be confirmed.")
                    if let savedReference, !savedReference.isEmpty {
                        self.attachmentInfo.stringValue = "\(missingMsg) (\(savedReference))"
                    } else {
                        self.attachmentInfo.stringValue = missingMsg
                    }
                    self.deleteStatusErrorRevision = nil
                    self.setActionableStatusError(missingMsg)
                    self.syncManualCopyFallbackIfVisible()
                case .serverRevoked:
                    self.draft.uploadedAttachment = nil
                    self.draft.uploadedAttachmentReference = nil
                    self.draft.restoredUpload = false
                    self.cachedMetadataInspection = .absent
                    self.displayedDeleteJobState = .none
                    self.invalidateInFlightAttachmentWork()
                    self.deleteAttachment.isHidden = true
                    self.attachmentInfo.stringValue = ErrorFeedback.text("Uploaded attachment deleted.")
                    self.clearDeleteStatusErrorIfCurrent()
                    self.syncManualCopyFallbackIfVisible()
                case .absentOnServerDiscarded:
                    self.draft.uploadedAttachment = nil
                    self.draft.uploadedAttachmentReference = nil
                    self.draft.restoredUpload = false
                    self.cachedMetadataInspection = .absent
                    self.displayedDeleteJobState = .none
                    self.invalidateInFlightAttachmentWork()
                    self.deleteAttachment.isHidden = true
                    self.attachmentInfo.stringValue = ErrorFeedback.text("No server upload was found; local draft removed.")
                    self.clearDeleteStatusErrorIfCurrent()
                    self.syncManualCopyFallbackIfVisible()
                case .recoveredValid:
                    let fresh = await self.inspectMetadataOffMain(incidentID)
                    guard !self.isClosed else { return }
                    self.cachedMetadataInspection = fresh
                    self.applyDeleteJobBinding(from: fresh, forceRebind: true)
                    self.refreshAttachmentInfoFromPersistedState()
                    self.setDeleteActionableStatusError(ErrorFeedback.text("Attachment record is readable again. Review and click Delete Uploaded Attachment to remove it."))
                case .pendingConfirmation:
                    let fresh = await self.inspectMetadataOffMain(incidentID)
                    guard !self.isClosed else { return }
                    self.cachedMetadataInspection = fresh
                    self.applyDeleteJobBinding(from: fresh, forceRebind: false)
                    self.deleteAttachment.isHidden = false
                    self.setDeleteActionableStatusError(ErrorFeedback.text("Deletion pending confirmation. Keep this entry and retry Delete shortly."))
                    self.updateSubmitAvailability()
                }
            } catch FeedbackAttachmentError.transientReadError {
                let fresh = await self.inspectMetadataOffMain(incidentID)
                guard !self.isClosed else { return }
                self.cachedMetadataInspection = fresh
                self.applyDeleteJobBinding(from: fresh, forceRebind: true)
                self.refreshAttachmentInfoFromPersistedState()
                self.setDeleteActionableStatusError(ErrorFeedback.text("Could not read attachment metadata. Local deletion record was preserved; check permissions and retry."))
            } catch {
                let fresh = await self.inspectMetadataOffMain(incidentID)
                guard !self.isClosed else { return }
                self.cachedMetadataInspection = fresh
                self.applyDeleteJobBinding(from: fresh, forceRebind: true)
                self.refreshAttachmentInfoFromPersistedState()
                self.setDeleteActionableStatusError(ErrorFeedback.text("Could not delete attachment. Keep this window and retry."))
            }
        }
    }
    private func restoreReviewedReadyStateAfterCancelledVerify() {
        if let existing = reviewedPackage, matchesPackageInputs(existing.selection, currentConsentSnapshot()) {
            revealFile.isEnabled = true
            if case .loaded(let jobMeta) = cachedMetadataInspection,
               (jobMeta.sharePublic ?? false) == draft.shareAttachment {
                let info = Self.restoredStatusMessage(for: jobMeta)
                attachmentInfo.stringValue = draft.documentName + " · " + info.text
            } else {
                attachmentInfo.stringValue = draft.documentName + " · " + ErrorFeedback.text("ZIP ready locally; not uploaded.")
            }
        } else {
            revealFile.isEnabled = false
            refreshAttachmentInfoFromPersistedState()
        }
        updateStatus(failed: nil, rebuildAttachmentIfNeeded: false)
        updateSubmitAvailability()
    }

    @objc private func toggleSharing(_ sender: NSButton) {
        guard uploadTask == nil else { sender.state = draft.shareAttachment ? .on : .off; return }
        pendingConsent = nil
        let wasVerifying = verifyingReviewedResources
        cancelActiveVerify()
        draft.shareAttachment = sender.state == .on
        draft.clearUploadedReceipt()
        syncManualCopyFallbackIfVisible()
        // Sharing toggle does not change ZIP contents when a reviewed package already matches inputs;
        // update visibility on it and clear any cancelled pre-upload verification busy state (Q25-10).
        if let existing = reviewedPackage, matchesPackageInputs(existing.selection, currentConsentSnapshot()) {
            reviewedPackage = ReviewedPackage(
                url: existing.url,
                fingerprint: existing.fingerprint,
                zipSHA256: existing.zipSHA256,
                selection: currentConsentSnapshot(fingerprint: existing.fingerprint, zipSHA256: existing.zipSHA256)
            )
            if wasVerifying {
                restoreReviewedReadyStateAfterCancelledVerify()
            } else {
                updateSubmitAvailability()
            }
            return
        }
        prepareAttachment()
    }
    @objc private func toggleDocument(_ sender: NSButton) {
        guard uploadTask == nil else { sender.state = draft.includeDocument ? .on : .off; return }
        pendingConsent = nil
        reviewedPackage = nil
        let wasVerifying = verifyingReviewedResources
        cancelActivePrepare()
        cancelActiveVerify()
        draft.includeDocument = sender.state == .on
        syncManualCopyFallbackIfVisible()
        prepareAttachment()
        // Q35-10: Clear stale "Preparing current document…" main status and recompute submit
        // availability after cancelling resource verification via exclusion, preserving any
        // independent launch or reply-tracking warning.
        if !draft.includeDocument && wasVerifying {
            updateStatus(failed: nil, rebuildAttachmentIfNeeded: false)
            updateSubmitAvailability()
        }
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
        applyChosenDocumentAsync(url)
    }

    /// Reads user-chosen replacement document off the main thread on a dedicated bounded pool
    /// separate from metadata inspection, with a logical deadline so a stalled volume restores
    /// controls cleanly and never blocks unrelated report windows (H5-12, S2-01, H6-04, H6-15, Q13-11).
    /// Captured pre-replacement selection so an unreadable or timed-out file choice preserves the
    /// user's previously captured Quick Look excerpt / document instead of discarding it (Q29-23).
    private struct PriorDocumentSelectionSnapshot {
        let materialContext: FeedbackMaterialContext?
        let attachmentResources: [URL]
        let includeDocument: Bool
        let shareAttachment: Bool
        let restoredUpload: Bool
        let restoredSourceDocumentMissing: Bool
        let attachmentURL: URL?
        let attachmentFingerprint: String?
        let attachmentZipSHA256: String?
        let attachmentZipVerified: Bool
        let preparedAttachmentJobKey: String?
        let uploadedAttachment: URL?
        let uploadedAttachmentReference: String?
        let uploadedAttachmentFingerprint: String?
        let uploadedAttachmentVisibility: String?
        // H31-03: Capture notes/diagnostics revisions alongside prior selection so any edit made
        // while replacement is pending prevents restoring an invalidated public/private receipt!
        let textEditRevision: UInt64
        let diagnosticsEditRevision: UInt64
        let includeDiagnostics: Bool
        let notes: String
        // H32-01: Preserve prior review record and resource digests across a failed document
        // replacement so subsequent on-disk resource edits cannot bypass review before upload.
        let reviewedPackage: ReviewedPackage?
        let reviewedResourceDigests: [String: String]?
    }

    private func capturePriorSelectionSnapshot() -> PriorDocumentSelectionSnapshot {
        PriorDocumentSelectionSnapshot(
            materialContext: draft.materialContext,
            attachmentResources: draft.attachmentResources,
            includeDocument: draft.includeDocument,
            shareAttachment: draft.shareAttachment,
            restoredUpload: draft.restoredUpload,
            restoredSourceDocumentMissing: draft.restoredSourceDocumentMissing,
            attachmentURL: draft.attachmentURL,
            attachmentFingerprint: draft.attachmentFingerprint,
            attachmentZipSHA256: draft.attachmentZipSHA256,
            attachmentZipVerified: draft.attachmentZipVerified,
            preparedAttachmentJobKey: draft.preparedAttachmentJobKey,
            uploadedAttachment: draft.uploadedAttachment,
            uploadedAttachmentReference: draft.uploadedAttachmentReference,
            uploadedAttachmentFingerprint: draft.uploadedAttachmentFingerprint,
            uploadedAttachmentVisibility: draft.uploadedAttachmentVisibility,
            textEditRevision: draft.textEditRevision,
            diagnosticsEditRevision: draft.diagnosticsEditRevision,
            includeDiagnostics: draft.includeDiagnostics,
            notes: notes.string,
            reviewedPackage: reviewedPackage,
            reviewedResourceDigests: reviewedResourceDigests
        )
    }

    /// Per-selection document replacement coordinator holding only a weak reference to
    /// `IncidentReportWindow` (zero closure retain cycles — Q34-01), preserving successfully read
    /// snapshots across both over-limit and in-limit off-main budget rechecks (Q34-13), and
    /// comparing exact serialized UTF-8 bytes so NFC/NFD edits never bypass rechecking (Q34-14).
    private final class DocumentReplacementOperation {
        enum WorkerOutcome {
            case evaluated(snapshot: FeedbackReproduction.Snapshot, fitsBudget: Bool)
            case readFailed(Error)
        }

        private weak var owner: IncidentReportWindow?
        private let url: URL
        private let priorSelection: PriorDocumentSelectionSnapshot
        private let token: UUID
        private let expectedMaterialRevision: UInt64
        private let deadline: Date
        private let capturedIncidentID: UUID
        private let capturedFormat: FeedbackDocumentFormat
        private let reader: (URL) throws -> FeedbackReproduction.Snapshot

        init(
            owner: IncidentReportWindow,
            url: URL,
            priorSelection: PriorDocumentSelectionSnapshot,
            token: UUID,
            expectedMaterialRevision: UInt64,
            deadline: Date,
            capturedIncidentID: UUID,
            capturedFormat: FeedbackDocumentFormat,
            reader: @escaping (URL) throws -> FeedbackReproduction.Snapshot
        ) {
            self.owner = owner
            self.url = url
            self.priorSelection = priorSelection
            self.token = token
            self.expectedMaterialRevision = expectedMaterialRevision
            self.deadline = deadline
            self.capturedIncidentID = capturedIncidentID
            self.capturedFormat = capturedFormat
            self.reader = reader
        }

        private static func tryAcquirePhysicalSlot() -> Bool {
            IncidentReportWindow.documentReplaceCapLock.lock()
            defer { IncidentReportWindow.documentReplaceCapLock.unlock() }
            if IncidentReportWindow.activeDocumentReplacePhysicalReads < IncidentReportWindow.maxConcurrentDocumentReplaceReads {
                IncidentReportWindow.activeDocumentReplacePhysicalReads += 1
                return true
            }
            return false
        }

        private static func releasePhysicalSlot() {
            IncidentReportWindow.documentReplaceCapLock.lock()
            IncidentReportWindow.activeDocumentReplacePhysicalReads = max(0, IncidentReportWindow.activeDocumentReplacePhysicalReads - 1)
            IncidentReportWindow.documentReplaceCapLock.unlock()
        }

        func start(initialReportForBudget: String) {
            let initialReportBytes = Data(initialReportForBudget.utf8)
            guard Self.tryAcquirePhysicalSlot() else {
                DispatchQueue.main.async {
                    self.handleWorkerResultOnMain(.readFailed(NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))), checkedReportBytes: initialReportBytes)
                }
                return
            }
            IncidentReportWindow.documentReplaceQueue.async {
                let outcome: WorkerOutcome
                do {
                    let snapshot = try self.reader(self.url)
                    let budgetOutcome = FeedbackReproduction.fitsWithinPackageBudgetDetailed(
                        source: snapshot.source,
                        mode: "document",
                        diagnostics: initialReportForBudget,
                        incident: self.capturedIncidentID,
                        originalURL: self.url,
                        resources: [],
                        provenance: "selected-at-report-time",
                        sourceFormat: self.capturedFormat
                    )
                    outcome = .evaluated(snapshot: snapshot, fitsBudget: budgetOutcome != .exceedsLimit)
                } catch {
                    outcome = .readFailed(error)
                }
                Self.releasePhysicalSlot()
                DispatchQueue.main.async {
                    self.handleWorkerResultOnMain(outcome, checkedReportBytes: initialReportBytes)
                }
            }
        }

        private func runBudgetRecheckOffMain(snapshot: FeedbackReproduction.Snapshot, reportForBudget: String) {
            let checkedReportBytes = Data(reportForBudget.utf8)
            guard Self.tryAcquirePhysicalSlot() else {
                finalizeOnMain(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))))
                return
            }
            IncidentReportWindow.documentReplaceQueue.async {
                let budgetOutcome = FeedbackReproduction.fitsWithinPackageBudgetDetailed(
                    source: snapshot.source,
                    mode: "document",
                    diagnostics: reportForBudget,
                    incident: self.capturedIncidentID,
                    originalURL: self.url,
                    resources: [],
                    provenance: "selected-at-report-time",
                    sourceFormat: self.capturedFormat
                )
                Self.releasePhysicalSlot()
                DispatchQueue.main.async {
                    self.handleWorkerResultOnMain(
                        .evaluated(snapshot: snapshot, fitsBudget: budgetOutcome != .exceedsLimit),
                        checkedReportBytes: checkedReportBytes
                    )
                }
            }
        }

        private func handleWorkerResultOnMain(_ outcome: WorkerOutcome, checkedReportBytes: Data) {
            guard let owner else { return }
            guard !owner.isClosed,
                  owner.uploadTask == nil,
                  owner.activeDocumentReplaceToken == token,
                  owner.draft.materialRevision == expectedMaterialRevision else { return }
            switch outcome {
            case .readFailed(let error):
                finalizeOnMain(.failure(error))
            case .evaluated(let snapshot, let fitsBudget):
                owner.draft.notes = owner.notes.string
                let liveReportForBudget = owner.draft.includeDiagnostics ? owner.draft.report : ""
                let liveReportBytes = Data(liveReportForBudget.utf8)
                // Q34-13 & Q34-14: Compare exact serialized UTF-8 bytes (so NFC -> NFD edits that
                // expand byte length never skip recheck) and recheck BOTH fit and over-limit
                // outcomes when the report changed before the deadline.
                if liveReportBytes != checkedReportBytes {
                    if Date() >= deadline {
                        finalizeOnMain(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                    } else {
                        runBudgetRecheckOffMain(snapshot: snapshot, reportForBudget: liveReportForBudget)
                    }
                } else if fitsBudget {
                    finalizeOnMain(.success(snapshot))
                } else {
                    finalizeOnMain(.failure(CocoaError(.fileReadTooLarge)))
                }
            }
        }

        private func finalizeOnMain(_ result: Result<FeedbackReproduction.Snapshot, Error>) {
            guard let owner else { return }
            owner.activeDocumentReplaceTimeoutWorkItem?.cancel()
            owner.activeDocumentReplaceTimeoutWorkItem = nil
            owner.activeDocumentReplaceToken = nil
            owner.includeFile.isEnabled = true
            owner.commitChosenDocumentResult(result, url: url, priorSelection: priorSelection)
        }
    }

    private func applyChosenDocumentAsync(_ url: URL) {
        guard uploadTask == nil else { return }
        let priorSelection = capturePriorSelectionSnapshot()
        let token = UUID()
        activeDocumentReplaceTimeoutWorkItem?.cancel()
        activeDocumentReplaceTimeoutWorkItem = nil
        activeDocumentReplaceToken = token
        cancelActivePrepare()
        pendingConsent = nil
        reviewedPackage = nil
        reviewedResourceDigests = nil
        cancelActiveVerify()
        // Advance materialRevision, reset public-sharing immediately (H6-15), and disable submit
        // while B loads so clicking Continue mid-read can never submit stale document A, while
        // keeping `priorSelection` ready to restore cleanly if reading B fails, times out, or hits
        // read-slot capacity (S2-01, H6-04, H6-15, Q29-23).
        draft.shareAttachment = false
        draft.materialRevision &+= 1
        let expectedMaterialRevision = draft.materialRevision
        displayedMaterialRevision = draft.materialRevision
        shareFile.state = .off
        shareFile.isEnabled = false
        includeFile.isEnabled = false
        revealFile.isEnabled = false
        submit.isEnabled = false
        attachmentInfo.stringValue = ErrorFeedback.text("Preparing current document…")

        let timeoutSeconds = max(0.05, documentReplaceTimeoutForTesting ?? defaultDocumentReplaceTimeout)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            guard let self,
                  !self.isClosed,
                  self.uploadTask == nil,
                  self.activeDocumentReplaceToken == token,
                  self.draft.materialRevision == expectedMaterialRevision else { return }
            self.activeDocumentReplaceTimeoutWorkItem = nil
            self.activeDocumentReplaceToken = nil
            self.includeFile.isEnabled = true
            self.commitChosenDocumentResult(
                .failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))),
                url: url,
                priorSelection: priorSelection
            )
        }
        activeDocumentReplaceTimeoutWorkItem = timeoutWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWorkItem)

        let reader = documentReaderForTesting ?? { try FeedbackReproduction.document($0) }
        let capturedIncidentID = draft.incident.id
        // Q32-02, Q33-02 & Q34-01: Sync live editor notes and execute scanning + budget checks on
        // the cycle-free `DocumentReplacementOperation` worker under the single deadline.
        draft.notes = notes.string
        let initialReportForBudget = draft.includeDiagnostics ? draft.report : ""
        let capturedFormat = FeedbackDocumentFormat.infer(from: url)

        let operation = DocumentReplacementOperation(
            owner: self,
            url: url,
            priorSelection: priorSelection,
            token: token,
            expectedMaterialRevision: expectedMaterialRevision,
            deadline: deadline,
            capturedIncidentID: capturedIncidentID,
            capturedFormat: capturedFormat,
            reader: reader
        )
        operation.start(initialReportForBudget: initialReportForBudget)
    }

    private func commitChosenDocumentResult(
        _ result: Result<FeedbackReproduction.Snapshot, Error>,
        url: URL,
        priorSelection: PriorDocumentSelectionSnapshot
    ) {
        switch result {
        case .success(let snapshot):
            // Mark user-chosen replacement files with selected-at-report-time provenance (H5-24) and
            // reset public sharing & prior upload links so replacements always start private (H6-15).
            draft.materialContext = .selectedAtReportTime(document: snapshot.source, url: url)
            draft.includeDocument = true
            draft.shareAttachment = false
            draft.restoredUpload = false
            draft.restoredSourceDocumentMissing = false
            draft.requiresDiagnosticsReview = false
            draft.attachmentResources = []
            draft.attachmentURL = nil
            draft.attachmentFingerprint = nil
            draft.attachmentZipSHA256 = nil
            draft.attachmentZipVerified = false
            draft.preparedAttachmentJobKey = nil
            draft.clearUploadedReceipt()
            syncManualCopyFallbackIfVisible()
            draft.materialRevision &+= 1
            // Keep displayedMaterialRevision synchronized with local document replacement so the
            // user's first Continue click proceeds immediately without rebuilding the ZIP (S5-27, H5-08).
            displayedMaterialRevision = draft.materialRevision
            syncIncludeDocumentTitle()
            includeFile.state = .on
            shareFile.state = .off
            shareFile.isEnabled = true
            updateSubmitAvailability()
            prepareAttachment()
        case .failure(let error):
            // Q29-23, Q31-08 & H31-03: Preserve the user's previously captured reproduction material
            // when the chosen replacement fails, exceeds the 20 MB package limit, times out, or hits
            // capacity limits. If notes or diagnostics changed while replacement was pending, restore
            // ONLY source/resources and leave the prior upload receipt & ZIP invalidated so a stale
            // link containing excluded diagnostics can never be copied, saved, or submitted!
            let isTooLarge = (error as? CocoaError)?.code == .fileReadTooLarge
            if priorSelection.materialContext != nil {
                let editsInvalidatedPriorReceipt = (
                    draft.diagnosticsEditRevision != priorSelection.diagnosticsEditRevision
                        || draft.textEditRevision != priorSelection.textEditRevision
                        || draft.includeDiagnostics != priorSelection.includeDiagnostics
                        || notes.string != priorSelection.notes
                )
                draft.materialContext = priorSelection.materialContext
                draft.attachmentResources = priorSelection.attachmentResources
                draft.includeDocument = priorSelection.includeDocument
                draft.restoredSourceDocumentMissing = priorSelection.restoredSourceDocumentMissing
                draft.preparedAttachmentJobKey = priorSelection.preparedAttachmentJobKey
                draft.materialRevision &+= 1
                displayedMaterialRevision = draft.materialRevision
                pendingConsent = nil
                // H32-01: Restore prior resource digests so any subsequent rebuild still detects
                // on-disk resource modifications, and rebind `reviewedPackage` to the new material
                // revision ONLY when prior inputs and verified ZIP still match; otherwise rebuild
                // locally without retaining unverified approval.
                reviewedResourceDigests = priorSelection.reviewedResourceDigests
                if editsInvalidatedPriorReceipt {
                    draft.shareAttachment = false
                    draft.restoredUpload = false
                    draft.attachmentURL = nil
                    draft.attachmentFingerprint = nil
                    draft.attachmentZipSHA256 = nil
                    draft.attachmentZipVerified = false
                    draft.clearUploadedReceipt()
                    reviewedPackage = nil
                } else {
                    draft.shareAttachment = priorSelection.shareAttachment
                    draft.restoredUpload = priorSelection.restoredUpload
                    draft.uploadedAttachment = priorSelection.uploadedAttachment
                    draft.uploadedAttachmentReference = priorSelection.uploadedAttachmentReference
                    draft.uploadedAttachmentFingerprint = priorSelection.uploadedAttachmentFingerprint
                    draft.uploadedAttachmentVisibility = priorSelection.uploadedAttachmentVisibility
                    let reboundCandidate = currentConsentSnapshot(
                        fingerprint: priorSelection.attachmentFingerprint,
                        zipSHA256: priorSelection.attachmentZipSHA256
                    )
                    if let priorReviewed = priorSelection.reviewedPackage,
                       draft.includeDocument,
                       priorSelection.attachmentURL == priorReviewed.url,
                       priorSelection.attachmentFingerprint == priorReviewed.fingerprint,
                       priorSelection.attachmentZipSHA256 == priorReviewed.zipSHA256,
                       priorSelection.attachmentZipVerified,
                       matchesPackageInputsIgnoringMaterialRevision(priorReviewed.selection, reboundCandidate) {
                        draft.attachmentURL = priorSelection.attachmentURL
                        draft.attachmentFingerprint = priorSelection.attachmentFingerprint
                        draft.attachmentZipSHA256 = priorSelection.attachmentZipSHA256
                        draft.attachmentZipVerified = true
                        reviewedPackage = ReviewedPackage(
                            url: priorReviewed.url,
                            fingerprint: priorReviewed.fingerprint,
                            zipSHA256: priorReviewed.zipSHA256,
                            selection: currentConsentSnapshot(
                                fingerprint: priorReviewed.fingerprint,
                                zipSHA256: priorReviewed.zipSHA256
                            )
                        )
                    } else {
                        draft.attachmentURL = nil
                        draft.attachmentFingerprint = nil
                        draft.attachmentZipSHA256 = nil
                        draft.attachmentZipVerified = false
                        reviewedPackage = nil
                    }
                }
                syncIncludeDocumentTitle()
                syncManualCopyFallbackIfVisible()
                includeFile.state = draft.includeDocument ? .on : .off
                shareFile.state = draft.shareAttachment ? .on : .off
                shareFile.isEnabled = draft.includeDocument
                revealFile.isEnabled = draft.attachmentURL != nil
                submit.title = ErrorFeedback.text((!isQuickLookFallback && draft.includeDocument) ? "Upload Attachment and Continue…" : "Continue Without Attachment…")
                let keptMsg = isTooLarge
                    ? ErrorFeedback.text("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample.")
                    : ErrorFeedback.text("Could not read the selected document. Your previous captured content was kept; choose another file or uncheck the attachment to continue.")
                attachmentInfo.stringValue = keptMsg
                setActionableStatusError(keptMsg)
                updateSubmitAvailability()
                if draft.includeDocument && (editsInvalidatedPriorReceipt || draft.attachmentURL == nil) {
                    prepareAttachment()
                }
            } else {
                draft.materialContext = nil
                draft.includeDocument = false
                draft.shareAttachment = false
                draft.restoredUpload = false
                draft.attachmentResources = []
                draft.attachmentURL = nil
                draft.attachmentFingerprint = nil
                draft.attachmentZipSHA256 = nil
                draft.attachmentZipVerified = false
                draft.preparedAttachmentJobKey = nil
                draft.clearUploadedReceipt()
                draft.materialRevision &+= 1
                displayedMaterialRevision = draft.materialRevision
                syncIncludeDocumentTitle()
                includeFile.state = .off
                shareFile.state = .off
                shareFile.isEnabled = false
                revealFile.isEnabled = false
                submit.title = ErrorFeedback.text("Continue Without Attachment…")
                // Q34-15: Distinguish size-limit, unsupported text encoding, timeout/busy, and
                // generic read errors when there is no prior material instead of always showing
                // the 20 MB size guidance.
                let nsError = error as NSError
                let isEncodingError = (error as? CocoaError)?.code == .fileReadInapplicableStringEncoding
                    || (nsError.domain == NSCocoaErrorDomain && nsError.code == CocoaError.fileReadInapplicableStringEncoding.rawValue)
                let isTimeoutOrBusy = nsError.domain == NSPOSIXErrorDomain
                    && (nsError.code == Int(ETIMEDOUT) || nsError.code == Int(EBUSY))
                let emptyBranchMsg: String
                if isTooLarge {
                    emptyBranchMsg = ErrorFeedback.text("Could not read this document within the 20 MB limit. Choose another file or paste a smaller sample.")
                } else if isEncodingError {
                    emptyBranchMsg = ErrorFeedback.text("Could not read this document because its text encoding is not supported. Convert it to UTF-8 or choose another file.")
                } else if isTimeoutOrBusy {
                    emptyBranchMsg = ErrorFeedback.text("Could not read the selected document in time. Try again or choose another file.")
                } else {
                    emptyBranchMsg = ErrorFeedback.text("Could not read the selected document. Choose another file or continue without an attachment.")
                }
                attachmentInfo.stringValue = emptyBranchMsg
                setActionableStatusError(emptyBranchMsg)
                updateSubmitAvailability()
            }
        }
    }

    internal var statusBannerToneForTesting: FeedbackStatusBanner.Tone? { statusBanner?.currentTone }

    /// Exposed internally for unit testing document replacement without a modal open panel.
    func applyChosenDocument(_ url: URL) {
        guard uploadTask == nil else { return }
        let priorSelection = capturePriorSelectionSnapshot()
        activeDocumentReplaceToken = nil
        pendingConsent = nil
        reviewedPackage = nil
        reviewedResourceDigests = nil
        cancelActivePrepare()
        cancelActiveVerify()
        let reader = documentReaderForTesting ?? { try FeedbackReproduction.document($0) }
        commitChosenDocumentResult(Result { try reader(url) }, url: url, priorSelection: priorSelection)
    }

    /// Exposed internally for unit testing async chooser races (Q9-03).
    func applyChosenDocumentAsyncForTesting(_ url: URL) {
        applyChosenDocumentAsync(url)
    }

    /// Exposed internally for unit testing Continue/verification actions (Q9-23).
    func triggerContinueForTesting() {
        openPage()
    }

    @objc private func openPage() {
        guard uploadTask == nil, !verifyingReviewedResources, !isReplacingDocument else { return }
        // H31-01: Refuse submission whenever displayed material OR diagnostics controls do not
        // match the live draft; refresh controls first so diagnostics can never be sent while
        // the checkbox appears unchecked.
        if hasUnsyncedDisplayedControls {
            refreshFromDraft(invalidateConsent: true, failed: false)
            return
        }
        draft.notes = notes.string
        if draft.requiresDiagnosticsReview {
            if technical.isHidden || draft.includeDiagnostics {
                expandTechnicalPanel()
                status.stringValue = ErrorFeedback.text("Legacy restored report: review diagnostic text before continuing.")
                return
            }
            draft.requiresDiagnosticsReview = false
            updateStatus(failed: false)
        }
        let consent = currentConsentSnapshot()
        if isQuickLookFallback {
            if let violation = ErrorFeedback.quickLookFeedbackRequestLimitViolation(draft, review: false, materialReview: false) {
                showQuickLookPayloadSizeError(for: .directGitHub, violation: violation)
                return
            }
            quickLookPayloadSizeValidationAction = nil
            quickLookPayloadSizeViolation = nil
            openFeedback(draft)
            return
        }
        if !draft.includeDocument {
            draft.includeDocument = false
            draft.clearUploadedReceipt()
            quickLookPayloadSizeValidationAction = nil
            quickLookPayloadSizeViolation = nil
            openFeedback(draft)
            return
        }
        if let blocked = persistedBlockingMessage() {
            updateSubmitAvailability()
            status.stringValue = blocked
            return
        }
        if let reviewed = reviewedPackage, matchesPackageInputs(reviewed.selection, consent) {
            let boundConsent = currentConsentSnapshot(fingerprint: reviewed.fingerprint, zipSHA256: reviewed.zipSHA256)
            verifyReviewedPackageAndUpload(reviewed, consent: boundConsent)
            return
        }
        prepareAttachment(consent: consent)
    }
    @objc private func copyReport() {
        // QS-03: Only sync `notes.string` back to `draft.notes` when the displayed editor matches
        // the latest merged material and text revisions so an unsynced busy editor never overwrites newer notes.
        if hasSyncedDisplayedNotes {
            draft.notes = notes.string
        }
        let attemptedReport = draft.finalReportText
        if copyToPasteboard(attemptedReport) {
            let wasVisible = !(manualCopyBox?.isHidden ?? true)
            manualCopyBox?.isHidden = true
            status.stringValue = ErrorFeedback.text("Report copied.")
            syncStatusBannerAppearance(for: status.stringValue)
            if wasVisible {
                fitWindowHeightToContent(animated: false)
            }
        } else {
            // Advance statusErrorRevision so a delayed in-flight Save Report completion cannot
            // overwrite this more recent Copy failure and its recovery guidance (Q20-13).
            // Populate a selectable full-report box with the exact attempted string (notes +
            // current diagnostics choice) instead of expanding raw diagnosticsText (Q25-07).
            statusErrorRevision &+= 1
            manualCopyText.string = attemptedReport
            manualCopyBox?.isHidden = false
            manualCopyText.selectAll(nil)
            status.stringValue = ErrorFeedback.text(
                isQuickLookFallback
                    ? "Could not copy the report. Select the text below to copy it."
                    : "Could not copy the report. Select the text or save it instead."
            )
            syncStatusBannerAppearance(for: status.stringValue)
            fitWindowHeightToContent(animated: false)
        }
    }
    @objc private func openAttachmentManager() {
        ErrorFeedback.openFollowUp(draft.incident)
    }

    /// Test hooks for asynchronous DestinationPublicationQueue-ordered Save Report verification (Q12-02, Q14-11).
    var saveReportDestinationProviderForTesting: (() -> URL?)?
    var replacementConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
    var saveReportFileWriterForTesting: ((String, URL) throws -> Void)?
    var detachedSaveFailurePresenterForTesting: ((IncidentDraft, String, URL, Error, @escaping () -> Void) -> Void)?
    var reportPublicationQueue: DestinationPublicationQueue = .shared

    func setNotesForTesting(_ text: String) {
        notes.string = text
        draft.notes = text
        displayedTextEditRevision = draft.textEditRevision
    }

    func saveReportForTesting() {
        saveReport()
    }

    @objc private func saveReport() {
        // Sandboxed Quick Look cannot write arbitrary folders via NSSavePanel (Q23-16).
        guard !isQuickLookFallback || saveReportDestinationProviderForTesting != nil else { return }
        if hasSyncedDisplayedNotes {
            draft.notes = notes.string
        }
        let reportText = draft.finalReportText
        let writtenBytes = Data(reportText.utf8)
        let expectedDraftID = draft.incident.id
        let snapshotDraft = IncidentDraft(draft.incident)
        snapshotDraft.notes = draft.notes
        snapshotDraft.includeDiagnostics = draft.includeDiagnostics
        snapshotDraft.customDiagnostics = draft.customDiagnostics
        snapshotDraft.includeDocument = draft.includeDocument
        snapshotDraft.shareAttachment = draft.shareAttachment
        snapshotDraft.attachmentFingerprint = draft.attachmentFingerprint
        snapshotDraft.uploadedAttachment = draft.uploadedAttachment
        snapshotDraft.uploadedAttachmentReference = draft.uploadedAttachmentReference
        snapshotDraft.uploadedAttachmentFingerprint = draft.uploadedAttachmentFingerprint
        snapshotDraft.uploadedAttachmentVisibility = draft.uploadedAttachmentVisibility
        let destination: URL?
        if let provider = saveReportDestinationProviderForTesting {
            destination = provider()
        } else {
            let panel = NSSavePanel(); panel.nameFieldStringValue = "FluxMarkdown-report.md"
            destination = panel.runModal() == .OK ? panel.url : nil
        }
        guard let url = destination else { return }
        saveReportAttemptID &+= 1
        let attemptID = saveReportAttemptID
        let capturedErrorRev = statusErrorRevision
        let customWriter = saveReportFileWriterForTesting
        let beforeHook = beforeSaveReportWriteHookForTesting
        let copyWriter = copyToPasteboard
        let destProvider = saveReportDestinationProviderForTesting
        let replaceConfirmProvider = replacementConfirmationProviderForTesting
        let detachedPresenter = detachedSaveFailurePresenterForTesting
        let pubQueue = reportPublicationQueue
        weak let hostWindow = self.window
        let ticket = pubQueue.reserveTicket(for: url)
        pubQueue.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: url) { [weak self, weak hostWindow] isSuperseded, expectation, selfPubRev, done in
            guard !isSuperseded() else {
                done(.superseded, nil)
                return
            }
            let resolvedExp: DestinationExpectation
            switch pubQueue.resolveEffectiveExpectationOffMain(
                targetURL: url,
                expectation: expectation,
                selfPublishedRevision: selfPubRev,
                hostWindow: hostWindow,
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
                    let windowActiveForAttempt = self != nil
                        && self?.isClosed == false
                        && self?.draft.incident.id == expectedDraftID
                        && self?.saveReportAttemptID == attemptID
                    if windowActiveForAttempt, let self {
                        self.statusErrorRevision &+= 1
                        self.status.stringValue = ErrorFeedback.text("Could not save the report. You can copy it instead.")
                        self.syncStatusBannerAppearance(for: self.status.stringValue)
                    } else {
                        IncidentNotice.presentDetachedSaveReportFailure(
                            draft: snapshotDraft,
                            reportText: reportText,
                            destination: url,
                            error: resolveError,
                            copyWriter: copyWriter,
                            destinationProvider: destProvider,
                            fileWriter: customWriter,
                            publicationQueue: pubQueue,
                            detachedPresenterOverride: detachedPresenter
                        )
                    }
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
                    try customWriter(reportText, url)
                    return PrivateFileWriter.lstatRevision(at: url)
                }
                beforeHook?(url)
                return try PrivateFileWriter.writeAtomicWithExpectation(
                    writtenBytes,
                    to: url,
                    expectation: resolvedExp,
                    selfPublishedRevision: selfPubRev
                )
            }
            switch result {
            case .success(let rev):
                done(.succeeded, rev)
            case .failure:
                done(.failed, nil)
            }
            DispatchQueue.main.async {
                let windowActiveForAttempt = self != nil
                    && self?.isClosed == false
                    && self?.draft.incident.id == expectedDraftID
                    && self?.saveReportAttemptID == attemptID
                switch result {
                case .success:
                    if windowActiveForAttempt, let self {
                        // Preserve newer errors and compare complete current report bytes against the
                        // written bytes so toggling attachment inclusion/sharing or editing notes/diagnostics
                        // accurately reports a previous snapshot instead of claiming current state was saved (H14-15, Q15-12).
                        guard self.statusErrorRevision == capturedErrorRev else { return }
                        let liveCopy = IncidentDraft(self.draft.incident)
                        liveCopy.notes = self.hasSyncedDisplayedNotes ? self.notes.string : self.draft.notes
                        liveCopy.includeDiagnostics = self.draft.includeDiagnostics
                        liveCopy.customDiagnostics = self.draft.customDiagnostics
                        liveCopy.includeDocument = self.draft.includeDocument
                        liveCopy.shareAttachment = self.draft.shareAttachment
                        liveCopy.attachmentFingerprint = self.draft.attachmentFingerprint
                        liveCopy.uploadedAttachment = self.draft.uploadedAttachment
                        liveCopy.uploadedAttachmentReference = self.draft.uploadedAttachmentReference
                        liveCopy.uploadedAttachmentFingerprint = self.draft.uploadedAttachmentFingerprint
                        liveCopy.uploadedAttachmentVisibility = self.draft.uploadedAttachmentVisibility
                        if Data(liveCopy.finalReportText.utf8) == writtenBytes {
                            self.status.stringValue = ErrorFeedback.text("Report saved.")
                        } else {
                            self.status.stringValue = ErrorFeedback.text("Previous report snapshot saved. Current edits are not in that file.")
                        }
                        self.syncStatusBannerAppearance(for: self.status.stringValue)
                    }
                case .failure(let writeError):
                    if windowActiveForAttempt, let self {
                        self.statusErrorRevision &+= 1
                        self.status.stringValue = ErrorFeedback.text("Could not save the report. You can copy it instead.")
                        self.syncStatusBannerAppearance(for: self.status.stringValue)
                    } else {
                        // Confirmed Save Report failed after window closure or after another Save to a
                        // different destination started: surface recoverable Copy / Save As for this exact snapshot (Q14-11).
                        IncidentNotice.presentDetachedSaveReportFailure(
                            draft: snapshotDraft,
                            reportText: reportText,
                            destination: url,
                            error: writeError,
                            copyWriter: copyWriter,
                            destinationProvider: destProvider,
                            fileWriter: customWriter,
                            publicationQueue: pubQueue,
                            detachedPresenterOverride: detachedPresenter
                        )
                    }
                }
            }
        }
    }
    func windowWillClose(_ notification: Notification) {
        isClosed = true
        if let jobsObserver {
            NotificationCenter.default.removeObserver(jobsObserver)
            self.jobsObserver = nil
        }
        pendingConsent = nil
        cancelActivePrepare()
        activeDocumentReplaceTimeoutWorkItem?.cancel()
        activeDocumentReplaceTimeoutWorkItem = nil
        activeDocumentReplaceToken = nil
        cancelActiveVerify()
        uploadTask?.cancel()
        // Retire temporary preparation directories created by this window (persisted journal ZIPs live elsewhere) (Q8-09).
        retireSupersededTemporaryAttachments(keeping: nil)
        // QS-03: Never overwrite newer merged notes with a stale editor buffer when closing while
        // an upload or queued material handoff kept `notes.string` unsynchronized.
        if hasSyncedDisplayedNotes {
            draft.notes = notes.string
        }
        onClose?()
    }
}
