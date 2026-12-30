import AppKit
import os.log

final class IncidentDraft {
    var incident: ErrorIncident
    var includeDiagnostics = true
    var notes = ""
    private var didPrepareDefaultContent = false
    var materialContext: FeedbackMaterialContext?
    var includeDocument = true
    var attachmentURL: URL?
    var shareAttachment = false
    var uploadedAttachmentReference: String?
    var uploadedAttachment: URL?
    var attachmentResources: [URL] = []
    var attachmentFingerprint: String?
    var restoredUpload = false
    var handoffMaterialUnavailableNotice: String?
    var handoffMaterialUnavailableReason: String?

    var documentName: String {
        materialContext?.displayName ?? materialContext?.originalURL?.lastPathComponent ?? "document.md"
    }

    func prepareDefaultContent() {
        guard !didPrepareDefaultContent else { return }
        didPrepareDefaultContent = true
        guard notes.isEmpty else { return }
        notes = ErrorFeedback.text("Observed problem:") + " " + ErrorFeedback.text(incident.displayTitle)
            + "\n" + ErrorFeedback.text("Source:") + " " + incident.source.rawValue
            + "\n" + ErrorFeedback.text("Operation:") + " " + incident.kind.rawValue
            + "\n" + ErrorFeedback.text("Failure category:") + " " + (incident.reason?.rawValue ?? "operationFailed")
            + "\n" + ErrorFeedback.text("App version:") + " " + (incident.environment["appVersion"] ?? "unknown")
    }

    func restoreNotes(_ value: String) {
        notes = value
        didPrepareDefaultContent = true
    }

    static var attachmentDirectoryOverride: URL?
    static var attachmentDirectory: URL {
        attachmentDirectoryOverride ?? FileManager.default.temporaryDirectory.appendingPathComponent("FluxMarkdown-FeedbackAttachments", isDirectory: true)
    }

    func prepareDocumentAttachment(in root: URL = IncidentDraft.attachmentDirectory) throws -> URL {
        guard includeDocument, let document = materialContext?.document else { throw CocoaError(.fileReadNoSuchFile) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        for child in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) where UUID(uuidString: child.lastPathComponent) != nil {
            if let date = try child.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date < Date().addingTimeInterval(-86400) {
                try? FileManager.default.removeItem(at: child)
            }
        }
        let folder = root.appendingPathComponent(incident.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let mode = (materialContext?.mode == "sample") ? "sample" : "document"
        let package = try FeedbackReproduction.prepare(
            source: document,
            mode: mode,
            diagnostics: includeDiagnostics ? report : "",
            incident: incident.id,
            originalURL: materialContext?.originalURL,
            resources: attachmentResources,
            provenance: materialContext?.provenance ?? "unknown"
        )
        let url = folder.appendingPathComponent("FluxMarkdown-reproduction.zip")
        try package.writeZIP(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        attachmentURL = url
        attachmentFingerprint = FeedbackAttachmentClient.digest(package.entries.reduce(into: Data()) { data, entry in
            data.append(Data(entry.name.utf8))
            data.append(0)
            data.append(Data(FeedbackAttachmentClient.digest(entry.data).utf8))
        })
        return url
    }

    init(_ incident: ErrorIncident) {
        self.incident = incident
    }

    var report: String {
        "Operation: \(incident.kind.rawValue)\nObserved result: \(incident.displayTitle)\n"
            + notes
            + (includeDiagnostics ? "\n\n" + incident.report : "")
    }

    var finalReportText: String {
        let header = "Operation: \(incident.kind.rawValue)\nObserved result: \(incident.displayTitle)\nIncident: \(incident.id.uuidString)\n"
        let ref = uploadedAttachmentReference.map { "Attachment reference: \($0)\n" }
            ?? uploadedAttachment.map { "Attachment: \($0.absoluteString)\n" } ?? ""
        return ref + header + notes + (includeDiagnostics ? "\n\n" + incident.report : "")
    }
}

/// App-owned errors share collection, recovery controls, and a single contextual feedback route.
enum ErrorFeedback {
    static let store: ErrorIncidentStore = {
        guard Bundle.main.bundleIdentifier == "com.xykong.Markdown" else { return ErrorIncidentStore() }
        return ErrorIncidentStore(fileURL: SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("error-incidents.json"))
    }()

    static var materialPresenter: ((IncidentDraft) -> Void)?
    static var liveMaterialDraftProvider: ((UUID) -> IncidentDraft?)?
    static var liveGeneralDraftSnapshotProvider: ((UUID) -> IncidentDraft?)?
    static var reportPrepared: ((ErrorIncident) -> Void)?
    static var showFollowUp: (() -> Void)?
    static var followRepliesEnabled: (() -> Bool)?
    static var setFollowReplies: ((Bool) -> Void)?
    static var supplementProvider: ((ErrorIncident, @escaping (ErrorIncident) -> Void) -> Void)?
    static var isRestoredAttachmentStillValid: ((UUID, String) -> Bool)?

    static var preferenceProvider: () -> AppearancePreference = { .shared }
    static var probeDefaultsProvider: () -> UserDefaults = { .standard }
    static var updateDiagnosticsProvider: () -> UpdateDiagnostics = { .shared }
    static var alertPresenterForTesting: ((ErrorIncident, String?, String?, (() -> Void)?) -> Void)?
    static var alertDraftPresenterForTesting: ((IncidentDraft, String?, String?, (() -> Void)?) -> Void)?
    static var secondaryRecoveryObserverForTesting: ((ErrorIncident, String, @escaping () -> Void) -> Void)?

    static let historyDidChangeNotification = Notification.Name("FluxMarkdownErrorHistoryDidChange")

    private static var pending = Set<UUID>()
    private static var windows: [UUID: IncidentReportWindow] = [:]
    private static var drafts: [UUID: IncidentDraft] = [:]
    private static var draftOrder: [UUID] = []
    private static let handoffQueue = DispatchQueue(label: "com.xykong.Markdown.FeedbackHandoffReceive", qos: .userInitiated)
    private static let probeLock = NSLock()
    private static var cachedProbeResult: String?

    enum QuickLookFeedbackTransport: Hashable {
        case directGitHub
        case hostReview
        case hostMaterials
        case hostFollowUp
    }

    static var isQuickLookProcess: Bool {
        Bundle.main.bundleIdentifier == "com.xykong.Markdown.QuickLook"
    }

    static var hasReviewableIncident: Bool {
        store.incidents.contains { $0.phase == .failed || $0.phase == .timeout }
    }

    static func text(_ key: String) -> String {
        NSLocalizedString(key, comment: "Error guidance and contextual feedback")
    }

    static func githubSubmissionDisclosure(includeDiagnostics: Bool) -> String {
        text(includeDiagnostics
            ? "Opens GitHub with this error and system information. You confirm publication there."
            : "Opens GitHub with this error summary only (diagnostics excluded). You confirm publication there.")
    }

    static func alertDisclosure(includeDiagnostics: Bool) -> String {
        githubSubmissionDisclosure(includeDiagnostics: includeDiagnostics) + " "
            + text("FluxMarkdown can check this public Issue for replies while running. Manage reminders in My Feedback.")
    }

    static func reportActionHelp(includeDiagnostics: Bool = true) -> String {
        githubSubmissionDisclosure(includeDiagnostics: includeDiagnostics)
    }

    static var disclosure: String {
        alertDisclosure(includeDiagnostics: true)
    }

    static func updateCachedQuickLookProbeResult(_ raw: String?) {
        probeLock.lock()
        cachedProbeResult = raw
        probeLock.unlock()
    }

    private static func remember(_ incoming: IncidentDraft) -> IncidentDraft {
        if let existing = drafts[incoming.incident.id] {
            if existing !== incoming {
                existing.includeDiagnostics = existing.includeDiagnostics && incoming.includeDiagnostics
                existing.includeDocument = existing.includeDocument && incoming.includeDocument
                if existing.notes.isEmpty { existing.notes = incoming.notes }
                if existing.materialContext == nil { existing.materialContext = incoming.materialContext }
            }
            return existing
        }
        drafts[incoming.incident.id] = incoming
        draftOrder.append(incoming.incident.id)
        while draftOrder.count > 100 {
            let oldest = draftOrder.removeFirst()
            if windows[oldest] == nil { drafts.removeValue(forKey: oldest) }
        }
        return incoming
    }

    static func rememberEditedDraft(_ incoming: IncidentDraft) {
        drafts[incoming.incident.id] = incoming
        if !draftOrder.contains(incoming.incident.id) {
            draftOrder.append(incoming.incident.id)
        }
    }

    static func cachedDraft(for incidentID: UUID) -> IncidentDraft? {
        drafts[incidentID]
    }

    static func restorePendingUploads() {
        for job in FeedbackAttachmentJob.all().filter({ !$0.opened }).prefix(3) {
            if let validator = isRestoredAttachmentStillValid, !validator(job.incident.id, job.key) {
                continue
            }
            showDraft(job.draft())
        }
    }

    @discardableResult
    static func clearHistory() -> Bool {
        let ok = store.clear()
        drafts = drafts.filter { windows[$0.key] != nil }
        draftOrder = draftOrder.filter { drafts[$0] != nil }
        NotificationCenter.default.post(name: historyDidChangeNotification, object: nil)
        return ok
    }

    static func clearHistoryAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        store.clearAsync(timeout: timeout) { ok in
            if ok {
                drafts = drafts.filter { windows[$0.key] != nil }
                draftOrder = draftOrder.filter { drafts[$0] != nil }
                NotificationCenter.default.post(name: historyDidChangeNotification, object: nil)
            }
            completion(ok)
        }
    }

    static func effectiveDiagnosticDeduplicationSignature(
        for kind: FailureKind,
        settingsOverrides: [String: Any] = [:],
        useCachedPreferences: Bool = false
    ) -> String {
        let prefs = preferenceProvider()
        var raw = useCachedPreferences ? prefs.cachedDiagnosticSettings : prefs.diagnosticSettings
        for (k, v) in settingsOverrides { raw[k] = v }
        let allSettings = DiagnosticSettings.sanitize(raw)
        let relevant = [.attribution, .update, .browser, .link, .fileRead, .fileTooLarge].contains(kind)
            ? allSettings.filter { $0.key == "uiLanguage" } : allSettings
        return relevant.keys.sorted().map { "\($0)=\(relevant[$0]!)" }.joined(separator: ";")
    }

    @discardableResult
    static func capture(
        _ kind: FailureKind,
        error: Error? = nil,
        phase: IncidentPhase = .failed,
        scope: UUID? = nil,
        reason: IncidentReason? = nil,
        targetVersion: String? = nil,
        renderingBlocker: FailureKind? = nil,
        recoveryAction: RendererRecoveryAction? = nil,
        stage: String? = nil,
        settingsOverrides: [String: Any] = [:],
        useCachedPreferences: Bool = false,
        frozenUILanguage: String? = nil,
        frozenSettings: [String: Any]? = nil,
        previewTestOverride: String? = nil
    ) -> ErrorIncident {
        let source: IncidentSource = isQuickLookProcess ? .quicklook : .app
        let prefs = preferenceProvider()
        let lang = frozenUILanguage ?? (useCachedPreferences ? prefs.cachedUILanguage : prefs.uiLanguage)
        var environment = useCachedPreferences
            ? DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: lang)
            : DiagnosticEnvironment.current(languagePreference: lang)
        if let targetVersion { environment["targetVersion"] = targetVersion }
        var rawSettings = frozenSettings ?? (useCachedPreferences ? prefs.cachedDiagnosticSettings : prefs.diagnosticSettings)
        for (k, v) in settingsOverrides { rawSettings[k] = v }
        let allSettings = DiagnosticSettings.sanitize(rawSettings)
        let settings = [.attribution, .update, .browser, .link, .fileRead, .fileTooLarge].contains(kind)
            ? allSettings.filter { $0.key == "uiLanguage" } : allSettings
        var incident = ErrorIncident(
            kind: kind,
            source: source,
            phase: phase,
            scope: scope,
            error: error,
            environment: environment,
            settings: settings,
            stage: stage
        )
        if kind == .update, let error {
            incident.updateSession = updateDiagnosticsProvider().freeze(error: error)
        }
        incident.reason = reason
        incident.recoveryAction = recoveryAction
        incident.renderingBlocker = renderingBlocker
        incident.historyUnavailable = store.unavailable
        let contextKeys = Set(incident.settings.keys)
        incident.settingChanges = prefs.history?.snapshot().events.filter { contextKeys.contains($0.key) }.suffix(5).compactMap {
            let change = IncidentSettingChange(key: $0.key, before: $0.oldValue, after: $0.newValue, date: $0.date)
            return change.isValid ? change : nil
        } ?? []
        if let previewTestOverride, ErrorIncident.allowedProbeOutcomes.contains(previewTestOverride) {
            incident.previewTest = previewTestOverride
        } else if source == .app, [.quickLook, .images, .previewLimit, .previewLimitBeyondApp].contains(kind) {
            probeLock.lock()
            let cached = cachedProbeResult
            probeLock.unlock()
            let result = cached ?? (useCachedPreferences ? "not-run" : (probeDefaultsProvider().string(forKey: "quickLookLastProbeResult") ?? "not-run"))
            incident.previewTest = ErrorIncident.allowedProbeOutcomes.contains(result) ? result : "unavailable"
        }
        let targetScope = scope ?? incident.scope
        incident.steps = store.relatedSteps(scope: targetScope, limit: 12)
        store.record(incident)
        if phase == .failed || phase == .timeout {
            NotificationCenter.default.post(name: historyDidChangeNotification, object: nil)
        }
        return incident
    }

    static func report(
        _ requestDraft: IncidentDraft,
        review: Bool = false,
        failure: ((IncidentDraft) -> Void)? = nil,
        onDeliveryFailure: ((IncidentDraft, Bool) -> Void)? = nil,
        onDeliveryFailureHandled: ((IncidentDraft, Bool) -> Bool)? = nil,
        onTrackingPending: ((IncidentDraft) -> Void)? = nil,
        onConfirmed: ((IncidentDraft) -> Void)? = nil,
        openURL: ((URL) -> Bool)? = nil,
        collectSupplement: Bool = true
    ) {
        if !Thread.isMainThread {
            DispatchQueue.main.async {
                self.report(
                    requestDraft,
                    review: review,
                    failure: failure,
                    onDeliveryFailure: onDeliveryFailure,
                    onDeliveryFailureHandled: onDeliveryFailureHandled,
                    onTrackingPending: onTrackingPending,
                    onConfirmed: onConfirmed,
                    openURL: openURL,
                    collectSupplement: collectSupplement
                )
            }
            return
        }
        let draft = remember(requestDraft)
        if let live = liveMaterialDraftProvider?(draft.incident.id), live !== draft {
            draft.materialContext = live.materialContext ?? draft.materialContext
            draft.attachmentResources = live.attachmentResources
        }
        let fail: (IncidentDraft, Bool) -> Void = { failedDraft, unconfirmed in
            if let onDeliveryFailureHandled, onDeliveryFailureHandled(failedDraft, unconfirmed) { return }
            if let onDeliveryFailure { onDeliveryFailure(failedDraft, unconfirmed); return }
            if let failure { failure(failedDraft); return }
            showDraft(failedDraft, failed: true, unconfirmed: unconfirmed)
        }

        if isQuickLookProcess && openURL == nil {
            var request = IncidentFeedbackRequest(
                incident: draft.incident,
                includeDiagnostics: draft.includeDiagnostics,
                notes: draft.notes
            )
            request.review = review
            request.includeDocument = review && draft.includeDocument && draft.materialContext?.document != nil
            request.operationID = UUID()
            request.trackReplies = followRepliesEnabled?() ?? true
            request.materialUnavailableReason = draft.handoffMaterialUnavailableReason

            if review, let doc = draft.materialContext?.document {
                let transfer = IncidentDocumentTransfer(
                    request: request,
                    document: doc,
                    sample: draft.materialContext?.sample,
                    displayName: IncidentDocumentTransfer.sanitizedDisplayName(draft.documentName, format: draft.materialContext?.sourceFormat),
                    sourceFormat: draft.materialContext?.sourceFormat,
                    windowScope: draft.materialContext?.windowScope,
                    startLineOffset: draft.materialContext?.startLineOffset,
                    startLineUnknown: draft.materialContext?.startLineUnknown
                )
                guard let data = try? JSONEncoder().encode(transfer) else { fail(draft, false); return }
                SearchLaunchClient.reportDocumentErrorWithOutcome(data) { outcome in
                    if outcome == .confirmed { onConfirmed?(draft) }
                    else { fail(draft, outcome == .unconfirmedTimeout) }
                }
            } else if !review {
                guard let data = try? JSONEncoder().encode(request) else { fail(draft, false); return }
                SearchLaunchClient.openPrefilledFeedbackIssue(data) { outcome in
                    switch outcome {
                    case .confirmed: onConfirmed?(draft)
                    case .confirmedTrackingPending: onTrackingPending?(draft)
                    case .failed: fail(draft, false)
                    case .unconfirmedTimeout: fail(draft, true)
                    }
                }
            } else {
                guard let data = try? JSONEncoder().encode(request) else { fail(draft, false); return }
                SearchLaunchClient.reportErrorWithOutcome(data) { outcome in
                    if outcome == .confirmed { onConfirmed?(draft) }
                    else { fail(draft, outcome == .unconfirmedTimeout) }
                }
            }
            return
        }

        if review {
            showDraft(draft, failed: false)
            return
        }

        guard !pending.contains(draft.incident.id) else { return }
        pending.insert(draft.incident.id)
        let release: () -> Void = {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { pending.remove(draft.incident.id) }
        }
        let open: (ErrorIncident) -> Void = { resolved in
            draft.incident = resolved
            let url = resolved.feedbackURL(
                includeDiagnostics: draft.includeDiagnostics,
                notes: draft.notes,
                attachment: draft.uploadedAttachment,
                attachmentReference: draft.uploadedAttachmentReference
            )
            let opener = openURL ?? { NSWorkspace.shared.open($0) }
            if opener(url) {
                reportPrepared?(resolved)
                if var job = (try? FeedbackAttachmentJob.loadIfPresent(resolved.id)) ?? nil {
                    job.opened = true
                    try? job.save(writeDocument: false)
                }
                onConfirmed?(draft)
            } else {
                pending.remove(draft.incident.id)
                fail(draft, false)
                return
            }
            release()
        }

        if collectSupplement, draft.incident.kind == .quickLook, let supplementProvider {
            var completed = false
            let finish: (ErrorIncident) -> Void = { value in
                DispatchQueue.main.async {
                    guard !completed else { return }
                    completed = true
                    open(value)
                }
            }
            supplementProvider(draft.incident, finish)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { finish(draft.incident) }
        } else {
            open(draft.incident)
        }
    }

    @discardableResult
    static func receive(
        _ url: URL,
        handoffDirectory: URL = IncidentDocumentTransfer.directory,
        reportHandler: ((IncidentDraft, Bool) -> Void)? = nil,
        handoffFailureHandler: ((ErrorIncident) -> Void)? = nil
    ) -> Bool {
        guard url.scheme == "markdownpreview", url.host == "report-error",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return false
        }
        let deliver: (IncidentDraft, Bool, Bool, Bool) -> Void = { draft, review, isMaterialReview, isFollowUp in
            if let reportHandler {
                reportHandler(draft, review)
                return
            }
            if isFollowUp {
                showFollowUp?()
            } else if isMaterialReview {
                prepareMaterials(draft)
            } else {
                report(draft, review: review)
            }
        }

        if let rawToken = items.first(where: { $0.name == "handoff" })?.value,
           let token = UUID(uuidString: rawToken) {
            handoffQueue.async {
                do {
                    let request = try IncidentFeedbackHandoff.consume(token: token, in: handoffDirectory)
                    let freshIncident = request.incident.withFreshIdentity()
                    let draft = IncidentDraft(freshIncident)
                    draft.includeDiagnostics = request.includeDiagnostics
                    if !request.notes.isEmpty { draft.restoreNotes(request.notes) }
                    if let transferToken = request.transferToken,
                       let transfer = try? IncidentDocumentTransfer.consume(token: transferToken, in: handoffDirectory) {
                        draft.materialContext = FeedbackMaterialContext(
                            document: transfer.document,
                            sample: transfer.sample,
                            originalURL: nil,
                            provenance: "captured-render-input",
                            displayName: transfer.displayName,
                            startLineOffset: transfer.startLineOffset ?? 0,
                            mode: "document",
                            sourceFormat: transfer.sourceFormat ?? .markdown,
                            windowScope: transfer.windowScope ?? .full,
                            startLineUnknown: transfer.startLineUnknown ?? false
                        )
                    } else if let sample = request.sample {
                        var ctx = FeedbackMaterialContext(
                            document: sample,
                            sample: sample,
                            originalURL: nil,
                            provenance: "captured-render-input",
                            displayName: "sample.md"
                        )
                        ctx.mode = "sample"
                        draft.materialContext = ctx
                    }
                    DispatchQueue.main.async {
                        // File-backed handoff without independent live peer proof always requires explicit review.
                        deliver(draft, true, request.materialReview == true, request.followUp == true)
                    }
                } catch {
                    DispatchQueue.main.async {
                        let failureIncident = capture(.general, error: error, stage: "handoff-expired", useCachedPreferences: true)
                        handoffFailureHandler?(failureIncident)
                    }
                }
            }
            return true
        }

        // Untrusted external `payload=` URL: never redeem transferToken, always assign fresh UUID and require review.
        guard let rawPayload = items.first(where: { $0.name == "payload" })?.value,
              let data = Data(base64Encoded: rawPayload),
              let request = IncidentFeedbackRequest.decode(data) else {
            return false
        }
        let draft = IncidentDraft(request.incident.withFreshIdentity())
        draft.includeDiagnostics = request.includeDiagnostics
        if !request.notes.isEmpty { draft.restoreNotes(request.notes) }
        deliver(draft, true, request.materialReview == true, request.followUp == true)
        return true
    }

    static func prepareMaterials(_ incomingDraft: IncidentDraft) {
        let draft = remember(incomingDraft)
        if isQuickLookProcess {
            var request = IncidentFeedbackRequest(
                incident: draft.incident,
                includeDiagnostics: draft.includeDiagnostics,
                notes: draft.notes
            )
            request.materialReview = true
            request.sample = draft.materialContext?.sample
            request.operationID = UUID()
            if let doc = draft.materialContext?.document {
                let transfer = IncidentDocumentTransfer(
                    request: request,
                    document: doc,
                    sample: draft.materialContext?.sample,
                    displayName: IncidentDocumentTransfer.sanitizedDisplayName(draft.documentName, format: draft.materialContext?.sourceFormat)
                )
                if let data = try? JSONEncoder().encode(transfer) {
                    SearchLaunchClient.reportDocumentErrorWithOutcome(data) { _ in }
                    return
                }
            }
            if let data = try? JSONEncoder().encode(request) {
                SearchLaunchClient.reportErrorWithOutcome(data) { _ in }
            }
            return
        }
        materialPresenter?(draft)
    }

    static func openFollowUp(_ incident: ErrorIncident) {
        if isQuickLookProcess {
            var request = IncidentFeedbackRequest(incident: incident, includeDiagnostics: false, notes: "")
            request.followUp = true
            request.operationID = UUID()
            if let data = try? JSONEncoder().encode(request) {
                SearchLaunchClient.reportErrorWithOutcome(data) { _ in }
            }
            return
        }
        showFollowUp?()
    }

    static func present(
        _ incident: ErrorIncident,
        title: String? = nil,
        guidance: String? = nil,
        recoveryTitle: String? = nil,
        recovery: (() -> Void)? = nil,
        secondaryRecoveryTitle: String? = nil,
        secondaryRecovery: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        if let secondaryRecoveryTitle, let secondaryRecovery {
            secondaryRecoveryObserverForTesting?(incident, secondaryRecoveryTitle, secondaryRecovery)
        }
        if let hook = alertPresenterForTesting {
            hook(incident, guidance, recoveryTitle, recovery)
            return
        }
        present(
            IncidentDraft(incident),
            title: title,
            guidance: guidance,
            recoveryTitle: recoveryTitle,
            recovery: recovery,
            secondaryRecoveryTitle: secondaryRecoveryTitle,
            secondaryRecovery: secondaryRecovery,
            onDismiss: onDismiss
        )
    }

    static func present(
        _ draft: IncidentDraft,
        title: String? = nil,
        guidance: String? = nil,
        recoveryTitle: String? = nil,
        recovery: (() -> Void)? = nil,
        secondaryRecoveryTitle: String? = nil,
        secondaryRecovery: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        if let secondaryRecoveryTitle, let secondaryRecovery {
            secondaryRecoveryObserverForTesting?(draft.incident, secondaryRecoveryTitle, secondaryRecovery)
        }
        if let hook = alertDraftPresenterForTesting {
            hook(draft, guidance, recoveryTitle, recovery)
            return
        }
        if let hook = alertPresenterForTesting {
            hook(draft.incident, guidance, recoveryTitle, recovery)
            return
        }
        guard !FeedbackPanelStyle.isRunningUnderXCTest else { return }
        let sharedDraft = remember(draft)
        let alert = NSAlert()
        alert.messageText = text(title ?? sharedDraft.incident.displayTitle)
        alert.informativeText = text(guidance ?? sharedDraft.incident.guidance)
        alert.accessoryView = IncidentFeedbackControls(draft: sharedDraft)
        var actions: [() -> Void] = []
        if let recoveryTitle, let recovery {
            alert.addButton(withTitle: text(recoveryTitle))
            actions.append(recovery)
        }
        if let secondaryRecoveryTitle, let secondaryRecovery {
            alert.addButton(withTitle: text(secondaryRecoveryTitle))
            actions.append(secondaryRecovery)
        }
        alert.addButton(withTitle: text("Report This Problem"))
        actions.append { report(sharedDraft, failure: { showDraft($0, failed: true) }) }
        alert.addButton(withTitle: text("Close"))
        let response = alert.runModal()
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if index >= 0 && index < actions.count {
            actions[index]()
        } else {
            onDismiss?()
        }
    }

    static func showDraft(
        _ incomingDraft: IncidentDraft,
        failed: Bool = false,
        unconfirmed: Bool = false,
        trackingPending: Bool = false
    ) {
        let draft = remember(incomingDraft)
        let controller: IncidentReportWindow
        if let existing = windows[draft.incident.id] {
            controller = existing
        } else {
            controller = IncidentReportWindow(draft: draft)
            controller.onClose = { windows.removeValue(forKey: draft.incident.id) }
            windows[draft.incident.id] = controller
        }
        controller.updateStatus(failed: failed, unconfirmed: unconfirmed)
        if !FeedbackPanelStyle.isRunningUnderXCTest {
            controller.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.makeKeyAndOrderFront(nil)
        }
    }

    static func showLatest() {
        guard let incident = store.incidents.last(where: { $0.phase == .failed || $0.phase == .timeout }) else { return }
        showDraft(IncidentDraft(incident))
    }
}
