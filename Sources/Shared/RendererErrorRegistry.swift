import AppKit
import Foundation

final class RendererErrorRegistry {
    var onFailure: ((IncidentDraft) -> Void)?
    /// Returning variant allowing the host to signal whether recovery was actually presented
    /// (returning `false` lets `ErrorFeedback.report` fall back to an independent native window).
    var onFailureHandled: ((IncidentDraft) -> Bool)?
    /// Outcome-aware failure presenter preserving `unconfirmed` timeout semantics across Quick Look handoffs.
    var onDeliveryFailure: ((IncidentDraft, Bool) -> Bool)?
    /// Presents the non-destructive reply-tracking warning when GitHub opened yet local marker
    /// persistence failed or timed out for a renderer-owned incident report.
    var onTrackingPending: ((IncidentDraft) -> Void)?
    var onRecover: ((ErrorIncident) -> Void)?
    private(set) var scope = UUID()
    private(set) var documentEpoch: UInt64 = 0

    private struct EvictedIncidentRecord {
        let incident: ErrorIncident
        let contextExpired: Bool
    }

    private var incidents: [String: ErrorIncident] = [:]
    private var rendererOrder: [String] = []
    private var evictedIncidents: [String: EvictedIncidentRecord] = [:]
    private var evictedOrder: [String] = []
    var sourceContext: (() -> (String, URL?)?)?
    var sourceLineOffset: (() -> Int)?
    var sourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?
    var sourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))?
    var captureSettingsOverrides: (() -> [String: Any])?
    private var contexts: [String: FeedbackMaterialContext] = [:]

    private var stagedScope: UUID?
    private var stagedSourceContext: (() -> (String, URL?)?)?
    private var stagedSourceLineOffset: (() -> Int)?
    private var stagedSourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?
    private var stagedSourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))?
    private var stagedCaptureSettingsOverrides: (() -> [String: Any])?

    private var pendingSameScopeRenderVersion: Int?
    private var pendingSameScopeGeneration: String?
    private var pendingSameScopeSourceContext: (() -> (String, URL?)?)?
    private var pendingSameScopeSourceLineOffset: (() -> Int)?
    private var pendingSameScopeSourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?
    private var pendingSameScopeSourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))?
    private var pendingSameScopeCaptureSettingsOverrides: (() -> [String: Any])?

    private var liveSessionPreferredAppearanceMode: String?
    private var liveSessionBaseFontSize: Double?
    private var liveSessionFinderPaneFontSize: Double?
    private var cachedSourceLineIndex: (url: URL?, utf8Count: Int, lineIndex: FeedbackMaterialContext.LineIndex)?

    func updateCurrentPreferredAppearanceMode(_ mode: String) {
        liveSessionPreferredAppearanceMode = mode
    }

    func updateCurrentFontSize(_ fontSize: Double, isCompact: Bool) {
        if isCompact {
            liveSessionFinderPaneFontSize = fontSize
        } else {
            liveSessionBaseFontSize = fontSize
        }
    }

    private func mergedCurrentSettingsOverrides() -> [String: Any] {
        var overrides = captureSettingsOverrides?() ?? [:]
        if let mode = liveSessionPreferredAppearanceMode {
            overrides["preferredAppearanceMode"] = mode
        }
        if let baseFont = liveSessionBaseFontSize {
            overrides["baseFontSize"] = baseFont
        }
        if let finderFont = liveSessionFinderPaneFontSize {
            overrides["finderPaneFontSize"] = finderFont
        }
        return overrides
    }

    func beginDocument() -> String {
        documentEpoch &+= 1
        liveSessionPreferredAppearanceMode = nil
        liveSessionBaseFontSize = nil
        liveSessionFinderPaneFontSize = nil
        return rotateScopeForSameDocument()
    }

    func rotateScopeForSameDocument() -> String {
        scope = UUID()
        stagedScope = nil
        stagedSourceContext = nil
        stagedSourceLineOffset = nil
        stagedSourceVirtualWrapperLines = nil
        stagedSourceWindowMetadata = nil
        stagedCaptureSettingsOverrides = nil
        discardSameScopeContext()
        incidents.removeAll()
        rendererOrder.removeAll()
        evictedIncidents.removeAll()
        evictedOrder.removeAll()
        contexts.removeAll()
        sourceContext = nil
        sourceLineOffset = nil
        sourceVirtualWrapperLines = nil
        sourceWindowMetadata = nil
        captureSettingsOverrides = nil
        liveSessionBaseFontSize = nil
        liveSessionFinderPaneFontSize = nil
        cachedSourceLineIndex = nil
        return scope.uuidString
    }

    func stageDocument() -> String {
        let next = UUID()
        stagedScope = next
        stagedSourceContext = nil
        stagedSourceLineOffset = nil
        stagedSourceVirtualWrapperLines = nil
        stagedSourceWindowMetadata = nil
        stagedCaptureSettingsOverrides = nil
        discardSameScopeContext()
        return next.uuidString
    }

    func setStagedContext(
        forGeneration generation: String,
        sourceContext: (() -> (String, URL?)?)?,
        sourceLineOffset: (() -> Int)?,
        sourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?,
        sourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))? = nil,
        captureSettingsOverrides: (() -> [String: Any])?
    ) {
        if stagedScope?.uuidString == generation {
            stagedSourceContext = sourceContext
            stagedSourceLineOffset = sourceLineOffset
            stagedSourceVirtualWrapperLines = sourceVirtualWrapperLines
            stagedSourceWindowMetadata = sourceWindowMetadata
            stagedCaptureSettingsOverrides = captureSettingsOverrides
        } else if scope.uuidString == generation {
            self.sourceContext = sourceContext
            self.sourceLineOffset = sourceLineOffset
            self.sourceVirtualWrapperLines = sourceVirtualWrapperLines
            self.sourceWindowMetadata = sourceWindowMetadata
            self.captureSettingsOverrides = captureSettingsOverrides
            self.liveSessionPreferredAppearanceMode = nil
            self.liveSessionBaseFontSize = nil
            self.liveSessionFinderPaneFontSize = nil
        }
    }

    var hasStagedScope: Bool { stagedScope != nil }

    func scopeUUID(forGeneration generation: String) -> UUID {
        if stagedScope?.uuidString == generation, let staged = stagedScope { return staged }
        return scope
    }

    func discardStagedDocument(generation: String) {
        guard stagedScope?.uuidString == generation else { return }
        discardAllStagedDocuments()
    }

    func stageSameScopeContext(
        forGeneration generation: String,
        renderVersion: Int,
        sourceContext: (() -> (String, URL?)?)?,
        sourceLineOffset: (() -> Int)?,
        sourceVirtualWrapperLines: (() -> (leading: Int, trailing: Int))?,
        sourceWindowMetadata: (() -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool))? = nil,
        captureSettingsOverrides: (() -> [String: Any])?
    ) {
        guard scope.uuidString == generation else { return }
        pendingSameScopeRenderVersion = renderVersion
        pendingSameScopeGeneration = generation
        pendingSameScopeSourceContext = sourceContext
        pendingSameScopeSourceLineOffset = sourceLineOffset
        pendingSameScopeSourceVirtualWrapperLines = sourceVirtualWrapperLines
        pendingSameScopeSourceWindowMetadata = sourceWindowMetadata
        pendingSameScopeCaptureSettingsOverrides = captureSettingsOverrides
    }

    @discardableResult
    func commitSameScopeContext(forGeneration generation: String, renderVersion: Int? = nil) -> Bool {
        guard scope.uuidString == generation,
              pendingSameScopeGeneration == generation,
              let pendingVer = pendingSameScopeRenderVersion,
              renderVersion == nil || renderVersion == pendingVer else {
            return false
        }
        if let ctx = pendingSameScopeSourceContext { sourceContext = ctx; cachedSourceLineIndex = nil }
        if let offset = pendingSameScopeSourceLineOffset { sourceLineOffset = offset }
        if let wrapper = pendingSameScopeSourceVirtualWrapperLines { sourceVirtualWrapperLines = wrapper }
        if let meta = pendingSameScopeSourceWindowMetadata { sourceWindowMetadata = meta }
        if let overrides = pendingSameScopeCaptureSettingsOverrides { captureSettingsOverrides = overrides }
        discardSameScopeContext()
        return true
    }

    func discardSameScopeContext(forRenderVersion renderVersion: Int? = nil) {
        if let renderVersion, pendingSameScopeRenderVersion != renderVersion { return }
        pendingSameScopeRenderVersion = nil
        pendingSameScopeGeneration = nil
        pendingSameScopeSourceContext = nil
        pendingSameScopeSourceLineOffset = nil
        pendingSameScopeSourceVirtualWrapperLines = nil
        pendingSameScopeSourceWindowMetadata = nil
        pendingSameScopeCaptureSettingsOverrides = nil
    }

    func discardAllStagedDocuments() {
        stagedScope = nil
        stagedSourceContext = nil
        stagedSourceLineOffset = nil
        stagedSourceVirtualWrapperLines = nil
        stagedSourceWindowMetadata = nil
        stagedCaptureSettingsOverrides = nil
        discardSameScopeContext()
    }

    @discardableResult
    func commitStagedDocument(generation: String) -> Bool {
        guard let staged = stagedScope, staged.uuidString == generation else { return false }
        scope = staged
        incidents.removeAll()
        rendererOrder.removeAll()
        evictedIncidents.removeAll()
        evictedOrder.removeAll()
        contexts.removeAll()
        sourceContext = stagedSourceContext
        cachedSourceLineIndex = nil
        sourceLineOffset = stagedSourceLineOffset
        sourceVirtualWrapperLines = stagedSourceVirtualWrapperLines
        sourceWindowMetadata = stagedSourceWindowMetadata
        captureSettingsOverrides = stagedCaptureSettingsOverrides
        liveSessionBaseFontSize = nil
        liveSessionFinderPaneFontSize = nil
        stagedScope = nil
        stagedSourceContext = nil
        stagedSourceLineOffset = nil
        stagedSourceVirtualWrapperLines = nil
        stagedSourceWindowMetadata = nil
        stagedCaptureSettingsOverrides = nil
        discardSameScopeContext()
        return true
    }

    func hasRendererIncident(kind: FailureKind) -> Bool {
        rendererOrder.contains { incidents[$0]?.kind == kind }
    }

    func nativeFailure(
        _ kind: FailureKind,
        phase: IncidentPhase = .failed,
        error: Error? = nil,
        reason: IncidentReason? = nil,
        renderingBlocker: FailureKind? = nil,
        stage: String? = nil,
        forGeneration generation: String? = nil,
        settingsOverrides explicitOverrides: [String: Any]? = nil
    ) -> ErrorIncident {
        let targetScope: UUID
        let resolvedOverrides: [String: Any]
        if let generation {
            if stagedScope?.uuidString == generation, let staged = stagedScope {
                targetScope = staged
                resolvedOverrides = explicitOverrides ?? stagedCaptureSettingsOverrides?() ?? [:]
            } else if scope.uuidString == generation {
                targetScope = scope
                resolvedOverrides = explicitOverrides ?? mergedCurrentSettingsOverrides()
            } else if let parsed = UUID(uuidString: generation) {
                targetScope = parsed
                resolvedOverrides = explicitOverrides ?? [:]
            } else {
                targetScope = scope
                resolvedOverrides = explicitOverrides ?? mergedCurrentSettingsOverrides()
            }
        } else {
            targetScope = scope
            resolvedOverrides = explicitOverrides ?? mergedCurrentSettingsOverrides()
        }
        let useCached = Thread.isMainThread
        let settingsSignature = ErrorFeedback.effectiveDiagnosticDeduplicationSignature(
            for: kind,
            settingsOverrides: resolvedOverrides,
            useCachedPreferences: useCached
        )
        let key = "native:\(targetScope.uuidString):\(kind.rawValue):\(phase.rawValue):\(reason?.rawValue ?? "none"):\(renderingBlocker?.rawValue ?? "none"):\(stage ?? "none"):\(settingsSignature)"
        let codes = ErrorIncident(kind: kind, source: .app, phase: phase, error: error).codes
        if let existing = incidents[key], existing.codes == codes { return existing }
        let incident = ErrorFeedback.capture(
            kind,
            error: error,
            phase: phase,
            scope: targetScope,
            reason: reason,
            renderingBlocker: renderingBlocker,
            stage: stage,
            settingsOverrides: resolvedOverrides,
            useCachedPreferences: useCached
        )
        if targetScope == scope {
            incidents[key] = incident
        }
        return incident
    }

    private func cachedLineIndex(for document: String, url: URL?) -> FeedbackMaterialContext.LineIndex {
        let count = document.utf8.count
        if let existing = cachedSourceLineIndex,
           existing.url == url,
           existing.utf8Count == count,
           existing.lineIndex.document == document {
            return existing.lineIndex
        }
        let built = FeedbackMaterialContext.LineIndex(document: document)
        cachedSourceLineIndex = (url: url, utf8Count: count, lineIndex: built)
        return built
    }

    private func recordRendererIncident(
        id: String,
        kind: FailureKind,
        reason: IncidentReason?,
        recoveryAction: RendererRecoveryAction?,
        lineStart: Int?,
        lineEnd: Int?
    ) -> ErrorIncident {
        while rendererOrder.count >= 100 {
            let oldest = rendererOrder.removeFirst()
            let hadContext = (contexts.removeValue(forKey: oldest) != nil)
            if let old = incidents.removeValue(forKey: oldest) {
                evictedIncidents[oldest] = EvictedIncidentRecord(incident: old, contextExpired: hadContext)
                evictedOrder.append(oldest)
                if evictedOrder.count > 1000 {
                    let drop = evictedOrder.removeFirst()
                    evictedIncidents.removeValue(forKey: drop)
                }
            }
        }
        let incident = ErrorFeedback.capture(
            kind,
            scope: scope,
            reason: reason,
            recoveryAction: recoveryAction,
            settingsOverrides: mergedCurrentSettingsOverrides(),
            useCachedPreferences: Thread.isMainThread
        )
        incidents[id] = incident
        rendererOrder.append(id)
        if let (document, url) = sourceContext?() {
            let offset = sourceLineOffset?() ?? 0
            let wrapper = sourceVirtualWrapperLines?() ?? (leading: 0, trailing: 0)
            let meta = sourceWindowMetadata?()
            let lineIdx = (lineStart != nil && lineEnd != nil) ? cachedLineIndex(for: document, url: url) : nil
            let capturedCtx = FeedbackMaterialContext.captured(
                document: document,
                url: url,
                first: lineStart,
                last: lineEnd,
                startLineOffset: offset,
                virtualWrapperLeadingLines: wrapper.leading,
                virtualWrapperTrailingLines: wrapper.trailing,
                sourceFormat: meta?.format,
                windowScope: meta?.scope ?? .full,
                startLineUnknown: meta?.startLineUnknown ?? false,
                lineIndex: lineIdx,
                includeReferenceContextSynchronously: false
            )
            contexts[id] = capturedCtx
            if let baseSample = capturedCtx.sample, let lineIdx {
                let labels = FeedbackMaterialContext.extractReferenceLabels(from: baseSample)
                if !labels.isEmpty && lineIdx.cachedLabeledFormulasIfReady() == nil {
                    let capturedScope = scope
                    lineIdx.loadLabeledFormulasAsync { [weak self] labelIndex in
                        guard let self, self.scope == capturedScope else { return }
                        guard var currentCtx = self.contexts[id], currentCtx.sample == baseSample else { return }
                        let enriched = FeedbackMaterialContext.appendReferenceContext(
                            baseSample,
                            labels: labels,
                            index: labelIndex
                        )
                        guard enriched != baseSample else { return }
                        currentCtx = FeedbackMaterialContext(
                            document: currentCtx.document,
                            sample: enriched,
                            originalURL: currentCtx.originalURL,
                            provenance: currentCtx.provenance,
                            displayName: currentCtx.displayName,
                            startLineOffset: currentCtx.startLineOffset,
                            mode: currentCtx.mode,
                            sourceFormat: currentCtx.sourceFormat,
                            windowScope: currentCtx.windowScope,
                            startLineUnknown: currentCtx.startLineUnknown
                        )
                        self.contexts[id] = currentCtx
                    }
                }
            }
        }
        return incident
    }

    func receive(_ body: [String: Any]) -> (incident: ErrorIncident, action: String)? {
        guard Set(body.keys).isSubset(of: Set(["action", "kind", "generation", "id", "reason", "recoveryAction", "lineStart", "lineEnd"])),
              let action = body["action"] as? String, ["record", "report", "inspect", "recover", "materials", "followUp"].contains(action),
              let generation = body["generation"] as? String, generation == scope.uuidString,
              let id = body["id"] as? String, id.utf8.count <= 32, !id.isEmpty, id.allSatisfy(\.isNumber),
              let rawKind = body["kind"] as? String, let kind = FailureKind(rawValue: rawKind),
              [.renderer, .source, .mermaid, .typst, .graphviz, .vega, .math, .search, .images, .copy, .link].contains(kind) else { return nil }
        let lineStart: Int?
        let lineEnd: Int?
        if body["lineStart"] != nil || body["lineEnd"] != nil {
            guard let first = body["lineStart"] as? Int, let last = body["lineEnd"] as? Int,
                  first > 0, first <= 100_000_000, last >= first, last <= 100_000_000, last - first < 100 else { return nil }
            lineStart = first
            lineEnd = last
        } else {
            lineStart = nil
            lineEnd = nil
        }
        let reason: IncidentReason?
        if let raw = body["reason"] {
            guard let value = raw as? String, let parsed = IncidentReason(rawValue: value) else { return nil }
            reason = parsed
        } else { reason = nil }
        let recoveryAction: RendererRecoveryAction?
        if let raw = body["recoveryAction"] {
            guard let value = raw as? String, let parsed = RendererRecoveryAction(rawValue: value) else { return nil }
            recoveryAction = parsed
        } else { recoveryAction = nil }
        if action == "record" {
            if incidents[id] == nil {
                _ = recordRendererIncident(id: id, kind: kind, reason: reason, recoveryAction: recoveryAction, lineStart: lineStart, lineEnd: lineEnd)
            }
        }
        if let incident = incidents[id], incident.kind == kind {
            return (incident, action)
        }
        if action != "record", let evicted = evictedIncidents[id], evicted.incident.kind == kind {
            return (evicted.incident, action)
        }
        return nil
    }

    internal func materialContextForTesting(id: String) -> FeedbackMaterialContext? {
        contexts[id]
    }

    func handle(_ body: Any) {
        guard let body = body as? [String: Any], let event = receive(body) else { return }
        if event.action == "recover" { onRecover?(event.incident); return }
        let capturedDocEpoch = documentEpoch
        let onFailureHandled: (IncidentDraft, Bool) -> Bool = { [weak self] draft, unconfirmed in
            guard let self, self.documentEpoch == capturedDocEpoch else { return false }
            if let outcomeHandler = self.onDeliveryFailure {
                return outcomeHandler(draft, unconfirmed)
            }
            if let handled = self.onFailureHandled {
                return handled(draft)
            }
            if let legacy = self.onFailure {
                legacy(draft)
                return true
            }
            return false
        }
        let onTrackingPendingCallback: (IncidentDraft) -> Void = { [weak self] draft in
            guard let self, self.documentEpoch == capturedDocEpoch else { return }
            self.onTrackingPending?(draft)
        }
        let draft = IncidentDraft(event.incident)
        if let id = body["id"] as? String {
            if let ctx = contexts[id] {
                draft.materialContext = ctx
            } else if let evicted = evictedIncidents[id], evicted.contextExpired {
                draft.handoffMaterialUnavailableReason = "excerptExpired"
                draft.handoffMaterialUnavailableNotice = ErrorFeedback.text("The original document excerpt is no longer retained after many errors. The original error details were preserved.")
            }
        }
        if event.action == "report" { ErrorFeedback.report(draft, onDeliveryFailureHandled: onFailureHandled, onTrackingPending: onTrackingPendingCallback) }
        if event.action == "inspect" { ErrorFeedback.report(draft, review: true, onDeliveryFailureHandled: onFailureHandled, onTrackingPending: onTrackingPendingCallback) }
        if event.action == "materials" { ErrorFeedback.prepareMaterials(draft) }
        if event.action == "followUp" { ErrorFeedback.openFollowUp(event.incident) }
    }
}

final class ErrorActionButton: NSButton {
    private let actionBlock: () -> Void
    init(title: String, action: @escaping () -> Void) {
        actionBlock = action
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        self.action = #selector(activate)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func activate() { actionBlock() }
}

/// Foundation recovery options integrate with system-presented document errors.
struct DocumentReadFailure: LocalizedError, RecoverableError, CustomNSError {
    let incident: ErrorIncident
    init(kind: FailureKind, error: Error, reason: IncidentReason? = nil) {
        incident = ErrorFeedback.capture(kind, error: error, reason: reason)
    }
    var errorDescription: String? { ErrorFeedback.text(incident.kind.title) }
    var recoverySuggestion: String? { ErrorFeedback.text(incident.guidance) + "\n\n" + ErrorFeedback.disclosure }
    var recoveryOptions: [String] { ["Choose Another File", "Report This Problem", "Review Feedback…", "Close"].map(ErrorFeedback.text) }
    static var errorDomain: String { "com.xykong.Markdown.DocumentRead" }
    var errorCode: Int {
        if incident.kind == .fileTooLarge { return CocoaError.fileReadTooLarge.rawValue }
        if incident.isEncodingFailure { return CocoaError.fileReadInapplicableStringEncoding.rawValue }
        return CocoaError.fileReadCorruptFile.rawValue
    }
    var errorUserInfo: [String: Any] {
        [
            NSLocalizedDescriptionKey: errorDescription ?? "",
            NSLocalizedRecoverySuggestionErrorKey: recoverySuggestion ?? "",
            NSLocalizedRecoveryOptionsErrorKey: recoveryOptions,
            NSRecoveryAttempterErrorKey: DocumentErrorRecoveryAttempter(failure: self)
        ]
    }
    func attemptRecovery(optionIndex: Int) -> Bool {
        DispatchQueue.main.async {
            if optionIndex == 0 { NSDocumentController.shared.openDocument(nil) }
            if optionIndex == 1 { ErrorFeedback.report(IncidentDraft(incident)) }
            if optionIndex == 2 { ErrorFeedback.report(IncidentDraft(incident), review: true) }
        }
        return false
    }
}

/// AppKit invokes these Objective-C selectors, not the Swift RecoverableError witness.
final class DocumentErrorRecoveryAttempter: NSObject {
    let failure: DocumentReadFailure
    init(failure: DocumentReadFailure) { self.failure = failure }

    override func attemptRecovery(fromError error: Error, optionIndex: Int) -> Bool {
        guard (0...3).contains(optionIndex) else { return false }
        return failure.attemptRecovery(optionIndex: optionIndex)
    }

    override func attemptRecovery(
        fromError error: Error,
        optionIndex: Int,
        delegate: Any?,
        didRecoverSelector: Selector?,
        contextInfo: UnsafeMutableRawPointer?
    ) {
        let recovered = attemptRecovery(fromError: error, optionIndex: optionIndex)
        guard let target = delegate as? NSObject,
              let selector = didRecoverSelector,
              target.responds(to: selector),
              let implementation = target.method(for: selector) else { return }
        typealias RecoveryCallback = @convention(c) (AnyObject, Selector, Bool, UnsafeMutableRawPointer?) -> Void
        unsafeBitCast(implementation, to: RecoveryCallback.self)(target, selector, recovered, contextInfo)
    }
}

extension DiagramBlockerEngine {
    var failureKind: FailureKind {
        switch self {
        case .mermaid: return .mermaid
        case .vega: return .vega
        case .graphviz: return .graphviz
        case .typst: return .typst
        }
    }

    static func failureKind(for engine: DiagramBlockerEngine?) -> FailureKind {
        engine?.failureKind ?? .diagram
    }
}
