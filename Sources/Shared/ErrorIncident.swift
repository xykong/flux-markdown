import Darwin
import Foundation

/// Wire format shared with the restricted launcher. No document identifiers or raw error text.
enum IncidentSource: String, Codable { case app, quicklook, cli }
enum IncidentReason: String, Codable { case operationFailed, invalidInput, moduleUnavailable, resourceUnavailable, mathSyntax, mathOutput, mathReference, mathLimit, exportLimit }
enum RendererRecoveryAction: String, Codable { case retry, chooseImageFolder, openDocument, exportHTML }
enum IncidentPhase: String, Codable { case started, failed, completed, timeout }
enum FailureKind: String, Codable, CaseIterable {
    case general
    case diagramExport, attribution, copy, usageSettings, update, relaunch, fileRead, fileSave, fileTooLarge, reload, exportHTML, exportPDF, renderer, rendererResources, source
    case diagram, mermaid, typst, graphviz, vega, math, search, quickLook, images, previewLimit, previewLimitBeyondApp, link, browser

    var title: String {
        switch self {
        case .general: return "Report an Issue"
        case .attribution: return "Promotion source could not be linked"

        case .diagramExport: return "Diagram could not be copied or saved"
        case .copy: return "Text could not be copied"
        case .usageSettings: return "Usage statistics preference could not be saved"
        case .update: return "Update could not be completed"
        case .relaunch: return "FluxMarkdown could not relaunch automatically"
        case .fileRead, .fileTooLarge: return "Document could not be opened"
        case .fileSave: return "File could not be saved"
        case .reload: return "Document could not be reloaded"
        case .exportHTML, .exportPDF: return "Export could not be completed"
        case .rendererResources: return "Preview could not start"
        case .renderer, .source: return "Document could not be displayed"
        case .diagram, .mermaid, .typst, .graphviz, .vega, .math: return "This diagram or formula could not be displayed"
        case .search: return "Search could not be completed"
        case .quickLook: return "Quick Look could not complete this operation"
        case .images: return "Some images could not be displayed"
        case .previewLimit, .previewLimitBeyondApp: return "This preview is incomplete"
        case .link, .browser: return "The destination could not be opened"
        }
    }
    var guidance: String {
        switch self {
        case .general: return "Review your report before continuing. The summary will be sent to GitHub; submitted issues are public."
        case .attribution: return "Source association is optional. Try again if the connection failed, or return to the promotion page for a fresh link. Your documents are unaffected."

        case .diagramExport: return "Try the diagram action again, or choose another writable folder. Your document is unchanged."
        case .copy: return "Select the text to copy it manually, or try the copy button again."
        case .usageSettings: return "Close FluxMarkdown and Quick Look to stop this session. Check available disk space, then try turning statistics off again."
        case .update: return "You can download the latest version and install it manually."
        case .relaunch: return "Your preference has been saved. Quit FluxMarkdown and open it again to apply the change."
        case .fileRead: return "Choose a readable UTF-8 Markdown file, or open it in your editor to check it."
        case .fileSave: return "Choose another writable folder, or copy the report instead."
        case .fileTooLarge: return "Open this document in your editor, or split it into smaller files before trying again."
        case .reload: return "Try reloading again when the file is available. Your current document has not been discarded."
        case .exportHTML, .exportPDF: return "Try exporting again and choose another writable folder."
        case .rendererResources: return "Download and reinstall FluxMarkdown, or open the document in your editor."
        case .renderer, .source: return "Try reloading the preview, or open the document in your editor."
        case .diagram, .mermaid, .typst, .graphviz, .vega, .math: return "Check the source syntax in your editor. The rest of the document is still available."
        case .search: return "Check the search expression, or open the document in FluxMarkdown and press Command-F."
        case .quickLook: return "Open the document in FluxMarkdown. You can also run Repair Quick Look from the Help menu."
        case .images: return "Open the document in FluxMarkdown to read beyond the preview limits."
        case .previewLimit: return "Only the first 2 MB is shown. Click Follow Changes to see the end, or open the document in FluxMarkdown to read all of it."
        case .previewLimitBeyondApp: return "Only the first 2 MB is shown. Click Follow Changes to see the end. The file is too large to open in FluxMarkdown."
        case .link: return "The link may point to a file that is not on this Mac, or to a path that is not relative to the document. Copy the link to open it manually, or check the path in your editor."
        case .browser: return "Open the destination in your browser or editor. You can copy a report if this keeps happening."
        }
    }
}

struct IncidentCode: Codable, Equatable {
    let domain: String
    let code: Int
    static let domains: Set<String> = ["SUSparkleErrorDomain", NSCocoaErrorDomain, NSPOSIXErrorDomain, NSURLErrorDomain, NSOSStatusErrorDomain, "WKErrorDomain", "com.xykong.Markdown.ExternalEditor", "other"]
}
struct IncidentStep: Codable {
    let kind: FailureKind
    let phase: IncidentPhase
    let date: Date
}

struct IncidentSettingChange: Codable {
    let key: String
    let before: String
    let after: String
    let date: Date
    var isValid: Bool {
        !ErrorIncident.cleanSettings([key: after]).isEmpty &&
        (["missing", "invalid"].contains(before) || !ErrorIncident.cleanSettings([key: before]).isEmpty) && (-62135596800...253402300799).contains(date.timeIntervalSince1970)
    }
}

/// Only public callback stages and recognized categories cross the feedback boundary.
enum UpdateStage: String, Codable {
    case observationStarted, checkStarted, appcastLoaded, updateFound, noUpdate, downloadStarted, downloadCompleted
    case downloadFailed, cancelled, extractionStarted, extractionCompleted, installHandoff
    case failed, cycleFinished
}
enum UpdateFailureCategory: String, Codable {
    case agentConnectionTimeout, installationDataTimeout, agentInvalidated, unclassified
}
struct UpdateSessionEvent: Codable {
    let stage: UpdateStage
    let date: Date
    let elapsed: TimeInterval
}
struct UpdateSessionSnapshot: Codable {
    let id: UUID
    var events: [UpdateSessionEvent]
    var failure: UpdateFailureCategory?
    var truncated: Bool
    var isValid: Bool {
        !events.isEmpty && events.count <= 32 && events.allSatisfy {
            (-62135596800...253402300799).contains($0.date.timeIntervalSince1970) &&
            $0.elapsed.isFinite && (0...604800).contains($0.elapsed)
        } && Swift.zip(events, events.dropFirst()).allSatisfy { $0.elapsed <= $1.elapsed }
    }
    var report: [String] {
        ["", "## Update session", "Session: \(id.uuidString)",
         "Failure category: \(failure?.rawValue ?? "unclassified")", "Events truncated: \(truncated)"] + events.map {
            "- \(ISO8601DateFormatter().string(from: $0.date)) (+\(String(format: "%.3f", $0.elapsed))s): \($0.stage.rawValue)"
        }
    }
}

struct ErrorIncident: Codable {
    let schema: Int
    let id: UUID
    let scope: UUID
    let date: Date
    let kind: FailureKind
    let source: IncidentSource
    let phase: IncidentPhase
    let codes: [IncidentCode]
    let environment: [String: String]
    let settings: [String: String]
    var steps: [IncidentStep]
    var settingChanges: [IncidentSettingChange]
    var previewTest: String?
    var historyUnavailable: Bool?
    var reason: IncidentReason?
    var recoveryAction: RendererRecoveryAction?
    var renderingBlocker: FailureKind?
    var stage: String?
    var quickLookCheck: IncidentQuickLookCheck?
    var updateSession: UpdateSessionSnapshot?

    /// Shared allowlisted stage constants for host report saves and spill cleanup (H30-12).
    enum Stage {
        static let reportSave = "report-save"
        static let archiveSave = "archive-save"
        static let reportSaveRestored = "report-save-restored"
        static let archiveSaveRestored = "archive-save-restored"
        static let failedSaveSpillCleanup = "failed-save-spill-cleanup"
    }

    /// Unified set of supported Quick Look self-test probe outcomes across persistence, capture,
    /// incident validation, and supplement sanitization (H30-14).
    static let allowedProbeOutcomes: Set<String> = [
        "rendered", "unconfirmed", "evidence-unavailable", "setup-failed", "not-run", "unavailable"
    ]

    static let allowedStages: Set<String> = [
        "preference-save", "diagnostic-history-save", "relaunch",
        "quit-save", "quit-save-preferences", "quit-save-history", "quit-save-followup", "quit-save-telemetry", "quit-save-publication", "quit-save-recovery", "quit-save-quicklook-repair", "quit-save-history-clear", "quit-save-material-spill", "quit-save-multiple",
        "history-clear", "help-open", "promotion-claim",
        "usage-enable", "usage-disable", "usage-read",
        "signature-launch", "signature-timeout", "signature-invalid",
        "launchservices", "launchservices-launch", "launchservices-timeout",
        "preview-order", "preview-order-rollback", "preview-order-readback",
        "preview-order-unconfirmed", "preview-order-ledger",
        "editor-restore", "editor-restore-unconfirmed", "editor-preservation-unconfirmed",
        "pluginkit-add", "pluginkit-use", "extension-enable-unconfirmed", "qlmanage-reset",
        "extension-election-read", "extension-election-ledger", "extension-election-rollback", "extension-election-ledger-retire",
        "repair-baseline-ledger", "repair-baseline-unrepresentable", "repair-commit-ledger", "repair-startup-recovery", "repair-ledger-lock", "repair-ledger-lock-busy",
        "launchservices-spotlight-scan", "repair-warning",
        "repair-warn-cache-editor", "repair-warn-cache-spotlight",
        "repair-warn-editor-spotlight", "repair-warn-cache-editor-spotlight",
        "repair-validate-arguments", "reconcile-validate-arguments", "reconcile-lock-busy", "reconcile-lock-failed", "reconcile-global-lock-busy", "reconcile-global-lock-failed", "reconcile-read-baseline", "reconcile-restore-failed",
        "self-test-validate-arguments", "diagnostics-validate-arguments", "default-state-validate-arguments", "default-roles-validate-arguments", "default-md-state-capture", "default-md-roles-capture", "register-validate-arguments", "cli-validate-arguments", "repair-failed",
        "self-test-setup", "self-test-log-unavailable", "self-test-unconfirmed",
        "handoff-expired",
        "follow-up-load", "follow-up-save", "follow-up-sync",
        "follow-up-conflict-resolve", "follow-up-notifications-auth", "follow-up-notifications-settings", "follow-up-notifications-delivery",
        "follow-up-open-reply", "follow-up-open-issue", "follow-up-copy-link", "follow-up-manual-link-url", "follow-up-manual-link",
        "attachment-delete", "attachment-review", "attachment-scan",
        "material-read", "material-validate", "material-package", "material-discard", "material-evict-cleanup",
        "material-zip-verify", "material-plain-save", "material-spill-restore", "material-spill-save", "material-spill-scan",
        "failed-save-scan", "reveal-failed-saves-folder",
        "validate-input", "read-input", "load-renderer", "render-markdown", "render-source", "image-analysis-timeout", "follow-status",
        "prepare-export", "write-html", "print-pdf", "commit-pdf", "timeout",
        "export-diagram", "export-image", "export-image-remote", "export-image-embedded", "export-timeout",
        "open-document", "open-link", "open-download-page", "copy-download-link", "copy-link", "finder-copy-path",
        "reveal-finder", "selection-deferred", "preflight-size",
        "external-editor", "report-copy", "report-browser", "github-open", "search-open",
        Stage.reportSave, Stage.archiveSave, Stage.reportSaveRestored, Stage.archiveSaveRestored, Stage.failedSaveSpillCleanup
    ]

    init(kind: FailureKind, source: IncidentSource, phase: IncidentPhase = .failed, scope: UUID? = nil,
         error: Error? = nil, environment: [String: String] = [:], settings: [String: String] = [:],
         stage: String? = nil) {
        schema = 1; id = UUID(); self.scope = scope ?? id; date = Date()
        self.kind = kind; self.source = source; self.phase = phase
        self.environment = Self.cleanEnvironment(environment)
        self.settings = Self.cleanSettings(settings)
        self.stage = stage.flatMap { Self.allowedStages.contains($0) ? $0 : nil }
        var chain: [IncidentCode] = [], current = error as NSError?
        while let item = current, chain.count < 8 {
            chain.append(IncidentCode(domain: IncidentCode.domains.contains(item.domain) ? item.domain : "other", code: item.code))
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        codes = chain; steps = []; settingChanges = []; previewTest = nil
    }

    private init(copying other: ErrorIncident, id: UUID, scope: UUID) {
        self.schema = other.schema
        self.id = id
        self.scope = scope
        self.date = other.date
        self.kind = other.kind
        self.source = other.source
        self.phase = other.phase
        self.codes = other.codes
        self.environment = other.environment
        self.settings = other.settings
        self.steps = other.steps
        self.settingChanges = other.settingChanges
        self.previewTest = other.previewTest
        self.historyUnavailable = other.historyUnavailable
        self.reason = other.reason
        self.recoveryAction = other.recoveryAction
        self.renderingBlocker = other.renderingBlocker
        self.stage = other.stage
        self.quickLookCheck = other.quickLookCheck
        self.updateSession = other.updateSession
    }

    /// Creates a validated clone with a brand-new incident and scope identity so untrusted external URLs
    /// can never collide with or reuse a locally remembered draft.
    func withFreshIdentity() -> ErrorIncident {
        let fresh = UUID()
        return ErrorIncident(copying: self, id: fresh, scope: fresh)
    }

    /// Restores a persisted general-feedback draft identity under its original UUID so saved
    /// reproduction materials remain discoverable and recoverable across relaunches (H30-01).
    static func restoredGeneralDraft(id: UUID, environment: [String: String]) -> ErrorIncident {
        let base = ErrorIncident(kind: .general, source: .app, phase: .started, environment: environment)
        return ErrorIncident(copying: base, id: id, scope: id)
    }

    /// Re-tags an already-captured incident for CLI output while preserving its original identity,
    /// sanitized error code chain, and diagnostic context (R45 Host F-14).
    func withCLIContext(
        environment: [String: String],
        stage fallbackStage: String,
        reason fallbackReason: IncidentReason
    ) -> ErrorIncident {
        let cleanedEnv = Self.cleanEnvironment(environment)
        let resolvedStage = self.stage ?? (Self.allowedStages.contains(fallbackStage) ? fallbackStage : nil)
        return ErrorIncident(
            copying: self,
            source: .cli,
            environment: cleanedEnv,
            stage: resolvedStage,
            reason: self.reason ?? fallbackReason
        )
    }

    private init(
        copying other: ErrorIncident,
        source: IncidentSource,
        environment: [String: String],
        stage: String?,
        reason: IncidentReason?
    ) {
        self.schema = other.schema
        self.id = other.id
        self.scope = other.scope
        self.date = other.date
        self.kind = other.kind
        self.source = source
        self.phase = other.phase
        self.codes = other.codes
        self.environment = environment
        self.settings = other.settings
        self.steps = other.steps
        self.settingChanges = other.settingChanges
        self.previewTest = other.previewTest
        self.historyUnavailable = other.historyUnavailable
        self.reason = reason
        self.recoveryAction = other.recoveryAction
        self.renderingBlocker = other.renderingBlocker
        self.stage = stage
        self.quickLookCheck = other.quickLookCheck
        self.updateSession = other.updateSession
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.utf8.count <= 128 && value.range(of: pattern, options: .regularExpression) != nil
    }
    static func cleanEnvironment(_ values: [String: String]) -> [String: String] {
        values.filter { key, value in
            if value == "unknown" { return ["appVersion", "targetVersion", "appBuild", "macOS", "macOSBuild", "architecture", "languagePreference"].contains(key) }
            switch key {
            case "appVersion", "targetVersion": return matches(value, #"^\d+(\.\d+){1,3}(-dev-[0-9-]+)?$"#)
            case "appBuild": return matches(value, #"^\d+$"#)
            case "macOS": return matches(value, #"^\d+\.\d+(\.\d+)?$"#)
            case "macOSBuild": return matches(value, #"^\d+[A-Z]\d+[a-z]?$"#)
            case "architecture": return ["arm64", "x86_64"].contains(value)
            case "languagePreference": return ["system", "en", "zh-Hans", "zh", "de", "fr", "es", "ar"].contains(value)
            default: return false
            }
        }
    }
    static let baseFontSizeRange: ClosedRange<Double> = 10...32
    static let finderPaneFontSizeRange: ClosedRange<Double> = 9...24

    static func cleanSettings(_ values: [String: String]) -> [String: String] {
        values.filter { key, value in
            switch key {
            case "baseFontSize": return Double(value).map { $0.isFinite && Self.baseFontSizeRange.contains($0) } ?? false
            case "finderPaneFontSize": return Double(value).map { $0.isFinite && Self.finderPaneFontSizeRange.contains($0) } ?? false
            case "enableMermaid", "enableKatex", "enableEmoji", "enableTypst", "showLineNumbers", "showCopyButtons", "collapseBlockquotesByDefault": return ["true", "false"].contains(value)
            case "preferredAppearanceMode": return ["system", "light", "dark"].contains(value)
            case "uiLanguage": return ["system", "en", "zh-Hans", "zh", "de", "fr", "es", "ar"].contains(value)
            case "contentsSide": return ["left", "right"].contains(value)
            case "defaultCopyFormat": return ["rich-text", "markdown", "plain-text"].contains(value)
            case "codeHighlightTheme": return ["default", "github", "monokai", "atom-one-dark"].contains(value)
            default: return false
            }
        }
    }
    static let unsupportedEncodingGuidance = "This file’s text encoding could not be recognized, or it is not a plain text file. Open it in your editor to check or save it as UTF-8."

    var isEncodingFailure: Bool {
        kind == .fileRead && codes.contains {
            $0.domain == NSCocoaErrorDomain && $0.code == CocoaError.fileReadInapplicableStringEncoding.rawValue
        }
    }

    var displayTitle: String {
        if kind == .relaunch && stage == "preference-save" {
            return "Preference could not be saved"
        }
        if kind == .renderer && stage == "follow-status" {
            return "Live updates stopped"
        }
        if kind == .usageSettings && stage == "usage-read" {
            return "Usage statistics status could not be read"
        }
        // R42 F-20: Distinguish unconfirmed XPC launch timeouts from definitive failures in
        // notice titles, accessibility labels, and diagnostic summaries.
        if phase == .timeout {
            if kind == .fileRead && stage == "open-document" {
                return "Opening document was not confirmed"
            }
            if kind == .search && stage == "search-open" {
                return "Opening search was not confirmed"
            }
            if kind == .browser && stage == "github-open" {
                return "Opening GitHub was not confirmed"
            }
        }
        return kind.title
    }

    var guidance: String {
        if kind == .relaunch && stage == "preference-save" {
            return "Could not save your preference. Keep FluxMarkdown open and try again, or check disk space and permissions."
        }
        if kind == .renderer && stage == "follow-status" {
            return "FluxMarkdown could not confirm live update status, so Follow Changes was paused. Your current preview is still visible. Restart Follow Changes or reload the document."
        }
        if kind == .usageSettings && stage == "usage-read" {
            return "Usage statistics status could not be read. Try again or turn statistics off explicitly."
        }
        if kind == .usageSettings && stage == "usage-enable" {
            return "FluxMarkdown could not save your usage statistics preference. Try turning usage statistics on again."
        }
        if kind == .usageSettings && stage == "usage-disable" {
            return "FluxMarkdown could not save your usage statistics preference. Try turning usage statistics off again."
        }
        if kind == .quickLook && stage == "signature-timeout" {
            return "Could not verify Quick Look signature in time. Try repairing Quick Look again."
        }
        if kind == .quickLook && stage == "signature-launch" {
            return "Could not start the system code-signature check. Try repairing Quick Look again."
        }
        if let renderingBlocker {
            switch renderingBlocker {
            case .math: return FailureKind.math.guidance
            case .diagram, .mermaid, .typst, .graphviz, .vega: return FailureKind.diagram.guidance
            case .images: return "Some images could not be loaded for export. Choose the image folder or check the image paths, then try again."
            case .renderer: return "Export preparation timed out while waiting for the page to finish rendering. Try exporting again."
            default: break
            }
        }
        if isEncodingFailure { return Self.unsupportedEncodingGuidance }
        return kind.guidance
    }

    var isValid: Bool {
        (renderingBlocker == nil || ([.math, .diagram, .mermaid, .typst, .graphviz, .vega, .images, .renderer].contains(renderingBlocker!) && [.exportHTML, .exportPDF].contains(kind))) &&
        (stage == nil || Self.allowedStages.contains(stage!)) &&
        schema == 1 && (-62135596800...253402300799).contains(date.timeIntervalSince1970) && codes.count <= 8 && steps.count <= 12 &&
        (quickLookCheck?.isValid ?? true) && (updateSession?.isValid ?? true) && settingChanges.count <= 5 && settingChanges.allSatisfy(\.isValid) &&
        (previewTest == nil || Self.allowedProbeOutcomes.contains(previewTest!)) &&
        codes.allSatisfy { IncidentCode.domains.contains($0.domain) } &&
        steps.allSatisfy { (-62135596800...253402300799).contains($0.date.timeIntervalSince1970) } &&
        environment == Self.cleanEnvironment(environment) && settings == Self.cleanSettings(settings)
    }
    func encoded() throws -> Data { try JSONEncoder().encode(self) }
    static func decode(_ data: Data) -> ErrorIncident? {
        guard data.count <= 16384, let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid else { return nil }
        return value
    }
    var report: String {
        let formatter = ISO8601DateFormatter()
        var lines = ["# FluxMarkdown error report", "Incident: \(id.uuidString)", "Time: \(formatter.string(from: date))",
                     "Source: \(source.rawValue)", "Operation: \(kind.rawValue)", "Phase: \(phase.rawValue)",
                     "Error chain: " + codes.map { "\($0.domain):\($0.code)" }.joined(separator: " → ")]
        lines += ["", "## Environment at failure"] + environment.keys.sorted().map { "- \($0): \(environment[$0]!)" }
        lines += ["", "## Settings at failure"] + settings.keys.sorted().map { "- \($0): \(settings[$0]!)" }
        lines += ["", "## Related operation events"] + steps.map { "- \(formatter.string(from: $0.date)): \($0.kind.rawValue) / \($0.phase.rawValue)" }
        if let updateSession { lines += updateSession.report }
        if let reason { lines += ["Failure category: \(reason.rawValue)"] }
        if let stage { lines += ["Stage: \(stage)"] }
        if let renderingBlocker { lines += ["Rendering blocker: \(renderingBlocker.rawValue)"] }
        if historyUnavailable == true { lines += ["", "Some diagnostic information is unavailable. This report includes the current incident."] }
        if let previewTest { lines += ["", "Last explicit preview test (historical, not proof of current rendering): \(previewTest)"] }
        lines += ["", "## Recent related settings changes"] + settingChanges.map { "- \(formatter.string(from: $0.date)): \($0.key) \($0.before) → \($0.after)" }
        if let check = quickLookCheck {
            lines += ["", "## Quick Look check collected at report time: \(formatter.string(from: check.date))"]
            lines += check.fields.keys.sorted().map { "- \($0): \(check.fields[$0]!)" }
        }
        return lines.joined(separator: "\n")
    }

    /// Encodes query items for application/x-www-form-urlencoded consumers (such as GitHub issue forms
    /// and URLSearchParams) so literal `+` is encoded as `%2B` instead of decoding to a space (S2-13).
    static func applyFormQueryItems(_ items: [URLQueryItem], to components: inout URLComponents) {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#")
        components.percentEncodedQuery = items.map { item in
            let encodedName = item.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? item.name
            guard let value = item.value else { return encodedName }
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(encodedName)=\(encodedValue)"
        }.joined(separator: "&")
    }

    /// Thread-safe test counter tracking URL query-encoding passes inside `feedbackURLWithMetadata` (Q12-11, QS-17).
    private static let urlBuildCountLock = NSLock()
    private static var _urlBuildCountForTesting: Int = 0
    static var urlBuildCountForTesting: Int {
        get {
            urlBuildCountLock.lock()
            defer { urlBuildCountLock.unlock() }
            return _urlBuildCountForTesting
        }
        set {
            urlBuildCountLock.lock()
            _urlBuildCountForTesting = newValue
            urlBuildCountLock.unlock()
        }
    }
    private static func incrementUrlBuildCountForTesting() {
        urlBuildCountLock.lock()
        _urlBuildCountForTesting &+= 1
        urlBuildCountLock.unlock()
    }

    func feedbackURLWithMetadata(
        includeDiagnostics: Bool = true,
        notes: String = "",
        useTemplate: Bool = false,
        attachment: URL? = nil,
        attachmentReference: String? = nil,
        customDiagnostics: String? = nil
    ) -> (url: URL, truncated: Bool) {
        let maxBytes = 6000
        let privateText = attachmentReference.flatMap { value -> String? in
            guard value.hasPrefix("FM-"), value.utf8.count == 67, value.dropFirst(3).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            return "\n\nAttachment reference: \(value) (private; maintainers only)\n"
        } ?? ""
        let attachmentText = !privateText.isEmpty ? privateText : attachment.map { "\n\n[Download reproduction ZIP](\($0.absoluteString))\n" } ?? ""
        let fixedHeader: String
        if kind == .general {
            fixedHeader = "Incident: \(id.uuidString)\n"
        } else {
            fixedHeader = "Operation: \(kind.rawValue)\nObserved result: \(titleForReport)\nIncident: \(id.uuidString)\n"
        }
        var userNotes = String(notes.prefix(600))
        var omissionNotice = ""
        var diagnostic = includeDiagnostics ? (customDiagnostics ?? report) : ""
        let issueTitle = kind == .general ? titleForReport : "[\(kind.rawValue)] \(titleForReport)"

        func buildURL(omission: String, notesValue: String, diagValue: String) -> URL {
            Self.incrementUrlBuildCountForTesting()
            var c = URLComponents(string: "https://github.com/xykong/flux-markdown/issues/new")!
            let description = omission + fixedHeader + notesValue
            var items = [URLQueryItem(name: "title", value: issueTitle)]
            if useTemplate {
                items.append(URLQueryItem(name: "template", value: "app_error.yml"))
                items.append(URLQueryItem(name: "description", value: attachmentText + description))
                if !diagValue.isEmpty { items.append(URLQueryItem(name: "diagnostics", value: diagValue)) }
            } else {
                // GitHub's plain issue editor works before a new template is published.
                items.append(URLQueryItem(name: "body", value: attachmentText + description + (diagValue.isEmpty ? "" : "\n\n" + diagValue)))
            }
            Self.applyFormQueryItems(items, to: &c)
            return c.url!
        }

        var url = buildURL(omission: omissionNotice, notesValue: userNotes, diagValue: diagnostic)
        var truncated = false
        if notes.count > 600 || url.absoluteString.utf8.count > maxBytes {
            truncated = true
            omissionNotice = "[Some details omitted; the full report is retained locally.]\n"
            url = buildURL(omission: omissionNotice, notesValue: userNotes, diagValue: diagnostic)
        }
        // Binary search the longest diagnostic line prefix fitting within `maxBytes` (O(log N) URL builds
        // instead of quadratic line-by-line re-encoding on 64 KiB multiline custom diagnostics, Q12-11).
        if url.absoluteString.utf8.count > maxBytes && !diagnostic.isEmpty {
            truncated = true
            let emptyDiagURL = buildURL(omission: omissionNotice, notesValue: userNotes, diagValue: "")
            if emptyDiagURL.absoluteString.utf8.count > maxBytes {
                diagnostic = ""
                url = emptyDiagURL
            } else {
                let diagLines = diagnostic.split(separator: "\n", omittingEmptySubsequences: false)
                var lo = 0
                var hi = diagLines.count - 1
                var bestURL = emptyDiagURL
                var bestCount = 0
                while lo <= hi {
                    let mid = (lo + hi) / 2
                    let candidate = mid == 0 ? "" : diagLines.prefix(mid).joined(separator: "\n")
                    let candidateURL = buildURL(omission: omissionNotice, notesValue: userNotes, diagValue: candidate)
                    if candidateURL.absoluteString.utf8.count <= maxBytes {
                        bestCount = mid
                        bestURL = candidateURL
                        lo = mid + 1
                    } else {
                        hi = mid - 1
                    }
                }
                diagnostic = bestCount == 0 ? "" : diagLines.prefix(bestCount).joined(separator: "\n")
                url = bestURL
            }
        }
        // Binary search the longest user-entered grapheme prefix fitting within `maxBytes` while
        // preserving the fixed Incident header and attachment reference (H25, Q12-11).
        if url.absoluteString.utf8.count > maxBytes && !userNotes.isEmpty {
            truncated = true
            let chars = Array(userNotes)
            var lo = 0
            var hi = chars.count - 1
            var bestURL = buildURL(omission: omissionNotice, notesValue: "", diagValue: diagnostic)
            var bestCount = 0
            while lo <= hi {
                let mid = (lo + hi) / 2
                let candidate = String(chars.prefix(mid))
                let candidateURL = buildURL(omission: omissionNotice, notesValue: candidate, diagValue: diagnostic)
                if candidateURL.absoluteString.utf8.count <= maxBytes {
                    bestCount = mid
                    bestURL = candidateURL
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            userNotes = String(chars.prefix(bestCount))
            url = bestURL
        }
        return (url, truncated)
    }

    func feedbackURL(
        includeDiagnostics: Bool = true,
        notes: String = "",
        useTemplate: Bool = false,
        attachment: URL? = nil,
        attachmentReference: String? = nil,
        customDiagnostics: String? = nil
    ) -> URL {
        feedbackURLWithMetadata(
            includeDiagnostics: includeDiagnostics,
            notes: notes,
            useTemplate: useTemplate,
            attachment: attachment,
            attachmentReference: attachmentReference,
            customDiagnostics: customDiagnostics
        ).url
    }
    private var titleForReport: String { displayTitle }
}

final class ErrorIncidentStore {
    private enum HistoryLoadOutcome {
        case loaded([ErrorIncident])
        case absent
        case unreadableOrInvalid
    }

    private static let fileLockTableLock = NSLock()
    private static var processLocksByPath: [String: NSLock] = [:]

    private static func withCrossProcessFileLock<T>(
        for fileURL: URL,
        deadline: Date? = nil,
        timeout: TimeInterval? = nil,
        _ body: () throws -> T
    ) throws -> T {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).lock")
        let key = lockURL.standardizedFileURL.path
        fileLockTableLock.lock()
        let localLock: NSLock
        if let existing = processLocksByPath[key] {
            localLock = existing
        } else {
            let created = NSLock()
            processLocksByPath[key] = created
            localLock = created
        }
        fileLockTableLock.unlock()

        let deadlineDate = deadline ?? timeout.map { Date().addingTimeInterval(max(0.05, $0)) }
        if let deadlineDate {
            guard Date() < deadlineDate, localLock.lock(before: deadlineDate) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            }
        } else {
            localLock.lock()
        }
        defer { localLock.unlock() }

        let fd: Int32 = lockURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(fd) }
        if let deadlineDate {
            while true {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
                let err = errno
                if err == EINTR { continue }
                if err != EWOULDBLOCK {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }
                if Date() >= deadlineDate {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                }
                usleep(15_000)
            }
        } else {
            while flock(fd, LOCK_EX) != 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    private final class ClearAttemptState {
        enum Phase { case pending, committing, succeeded, failedOrExpired }
        private let lock = NSLock()
        private var phase: Phase = .pending
        private var completion: ((Bool) -> Void)?
        private var timer: DispatchSourceTimer?

        init(completion: @escaping (Bool) -> Void) {
            self.completion = completion
        }

        func attachTimer(_ timer: DispatchSourceTimer) {
            lock.lock()
            if phase == .pending {
                self.timer = timer
            } else {
                timer.cancel()
            }
            lock.unlock()
        }

        var isExpiredOrSettled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return phase != .pending
        }

        func tryClaimCommit(before deadline: Date) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard phase == .pending, Date() < deadline else { return false }
            phase = .committing
            timer?.cancel()
            timer = nil
            return true
        }

        func expireIfPending() -> ((Bool) -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            guard phase == .pending else { return nil }
            phase = .failedOrExpired
            timer?.cancel()
            timer = nil
            let cb = completion
            completion = nil
            return cb
        }

        func settle(_ ok: Bool) -> ((Bool) -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            guard phase == .pending || phase == .committing else { return nil }
            phase = ok ? .succeeded : .failedOrExpired
            timer?.cancel()
            timer = nil
            let cb = completion
            completion = nil
            return cb
        }
    }

    private struct QueuedIncident {
        let revision: UInt64
        let incident: ErrorIncident
    }

    private let fileURL: URL?
    private let asyncPersistence: Bool
    private let lock = NSRecursiveLock()
    private let persistQueue = DispatchQueue(label: "com.xykong.Markdown.ErrorIncidentStore.IO", qos: .utility)
    private var values: [ErrorIncident] = []
    private var nextRecordRevision: UInt64 = 0
    private var uncommittedAdditions: [QueuedIncident] = []
    private final class ClearDrainWaiter {
        let id = UUID()
        let timer: DispatchSourceTimer
        let completion: (Bool) -> Void
        var hadFailure = false

        init(timer: DispatchSourceTimer, completion: @escaping (Bool) -> Void) {
            self.timer = timer
            self.completion = completion
        }
    }

    private var pendingClearCount = 0
    private var clearDrainWaiters: [ClearDrainWaiter] = []
    private var needsHistoryRecovery = false
    private var _unavailable = false
    var beforeWriteForTesting: (() -> Void)?
    /// Test-injectable lock timeout for ordinary incident persistence writes (Q14-09).
    var ordinaryWriteLockTimeoutForTesting: TimeInterval?
    private static let defaultOrdinaryWriteLockTimeout: TimeInterval = 5.0

    var hasPendingClear: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingClearCount > 0
    }

    var hasPendingPersistenceWork: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingClearCount > 0 || !uncommittedAdditions.isEmpty
    }

    /// Waits up to `timeout` seconds for any in-flight `clearAsync` operations to finish on disk
    /// before quitting, returning `true` ONLY when every pending clear succeeded (H14-07).
    func waitForPendingClearsAsync(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        lock.lock()
        if pendingClearCount == 0 {
            lock.unlock()
            DispatchQueue.main.async { completion(true) }
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        let waiter = ClearDrainWaiter(timer: timer, completion: completion)
        timer.schedule(deadline: .now() + max(0.05, timeout))
        timer.setEventHandler { [weak self, weak waiter] in
            guard let self, let waiter else { return }
            self.lock.lock()
            let idx = self.clearDrainWaiters.firstIndex { $0.id == waiter.id }
            let removed = idx.map { self.clearDrainWaiters.remove(at: $0) }
            self.lock.unlock()
            removed?.timer.cancel()
            if let cb = removed?.completion {
                DispatchQueue.main.async { cb(false) }
            }
        }
        clearDrainWaiters.append(waiter)
        lock.unlock()
        timer.resume()
    }

    private func recordClearFinished(succeeded: Bool) {
        lock.lock()
        pendingClearCount = max(0, pendingClearCount - 1)
        if !succeeded {
            for w in clearDrainWaiters { w.hadFailure = true }
        }
        let waiters: [(ClearDrainWaiter, Bool)]
        if pendingClearCount == 0 && !clearDrainWaiters.isEmpty {
            waiters = clearDrainWaiters.map { ($0, !$0.hadFailure) }
            clearDrainWaiters.removeAll()
        } else {
            waiters = []
        }
        lock.unlock()
        for (waiter, ok) in waiters {
            waiter.timer.cancel()
            DispatchQueue.main.async { waiter.completion(ok) }
        }
    }

    var unavailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _unavailable
    }

    var incidents: [ErrorIncident] { lock.lock(); defer { lock.unlock() }; return values }

    private static func loadHistory(
        from fileURL: URL,
        reader: ((URL) throws -> Data)? = nil
    ) -> HistoryLoadOutcome {
        // Open ONCE via BoundedFileReader enforcing O_NOFOLLOW, regular-file check, and byte cap on
        // the single open descriptor so concurrent replacement/growth cannot bypass the limit (Q22-48).
        let data: Data
        do {
            data = try (reader?(fileURL) ?? BoundedFileReader.read(fileURL, maxBytes: 65536, rejectSymlink: true))
        } catch {
            let ns = error as NSError
            if (ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileReadNoSuchFile.rawValue)
                || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT)) {
                return .absent
            }
            return .unreadableOrInvalid
        }
        guard let decoded = try? JSONDecoder().decode([ErrorIncident].self, from: data),
              decoded.count <= 100,
              decoded.allSatisfy(\.isValid) else {
            return .unreadableOrInvalid
        }
        return .loaded(decoded)
    }

    init(
        fileURL: URL? = nil,
        asyncPersistence: Bool = false,
        deferInitialDiskLoad: Bool = false,
        initialDiskReaderForTesting: ((URL) throws -> Data)? = nil,
        onDeferredLoadComplete: (() -> Void)? = nil
    ) {
        self.fileURL = fileURL
        self.asyncPersistence = asyncPersistence
        guard let fileURL else { return }
        if deferInitialDiskLoad {
            // R45 F-07: Never perform synchronous disk I/O on the main thread during cold host
            // startup. Load on the serial `persistQueue` so any intervening `record`/`clear` calls
            // execute strictly after initial load and merge cleanly without losing events.
            persistQueue.async { [weak self] in
                guard let self else { return }
                let outcome = Self.loadHistory(from: fileURL, reader: initialDiskReaderForTesting)
                self.lock.lock()
                switch outcome {
                case .loaded(let decoded):
                    var merged = decoded
                    for queued in self.uncommittedAdditions {
                        merged.removeAll { $0.id == queued.incident.id }
                        merged.append(queued.incident)
                    }
                    while merged.count > 100 { merged.removeFirst() }
                    self.values = merged
                case .absent:
                    break
                case .unreadableOrInvalid:
                    self._unavailable = true
                    self.needsHistoryRecovery = true
                }
                self.lock.unlock()
                if let onDeferredLoadComplete {
                    DispatchQueue.main.async { onDeferredLoadComplete() }
                }
            }
            return
        }
        switch Self.loadHistory(from: fileURL, reader: initialDiskReaderForTesting) {
        case .loaded(let decoded):
            values = decoded
        case .absent:
            break
        case .unreadableOrInvalid:
            // Preserve pre-existing unreadable history instead of clobbering it on the first new event (Q9-07).
            _unavailable = true
            needsHistoryRecovery = true
        }
    }

    func record(_ incident: ErrorIncident) {
        guard incident.isValid else { return }
        let syncSemaphore: DispatchSemaphore? = (fileURL != nil && !asyncPersistence) ? DispatchSemaphore(value: 0) : nil
        // Hold `lock` across revision allocation AND serial `persistQueue.async` admission so a
        // record with revision N+1 can never enter `persistQueue` ahead of a clear whose boundary is N (Q15-03).
        lock.lock()
        nextRecordRevision &+= 1
        let rev = nextRecordRevision
        values.removeAll { $0.id == incident.id }; values.append(incident)
        while values.count > 100 { values.removeFirst() }
        uncommittedAdditions.removeAll { $0.incident.id == incident.id }
        uncommittedAdditions.append(QueuedIncident(revision: rev, incident: incident))
        while uncommittedAdditions.count > 100 { uncommittedAdditions.removeFirst() }
        if fileURL != nil {
            persistQueue.async { [weak self] in
                _ = self?.persistOnDiskWorker(maxRevision: rev)
                syncSemaphore?.signal()
            }
        }
        lock.unlock()
        syncSemaphore?.wait()
    }

    /// Waits for all queued off-main incident persistence tasks to complete.
    func flush() {
        persistQueue.sync {}
    }

    func flushAsync(timeout: TimeInterval? = nil, completion: ((Bool) -> Void)? = nil) {
        let settleLock = NSLock()
        var settled = false
        var timer: DispatchSourceTimer?
        func finish(_ ok: Bool) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let t = timer; timer = nil
            settleLock.unlock()
            t?.cancel()
            if let completion {
                DispatchQueue.main.async { completion(ok) }
            }
        }
        if let timeout {
            let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            source.schedule(deadline: .now() + max(0.05, timeout))
            source.setEventHandler { finish(false) }
            settleLock.lock(); timer = source; settleLock.unlock()
            source.resume()
        }
        lock.lock()
        let flushMaxRev = nextRecordRevision
        persistQueue.async { [weak self] in
            guard let self else { finish(false); return }
            let ok = self.persistOnDiskWorker(maxRevision: flushMaxRev)
            finish(ok)
        }
        lock.unlock()
    }

    /// Clears persisted error history asynchronously off the main thread using an absolute deadline
    /// captured at request time so an earlier blocked save cannot stretch the timeout or let an
    /// expired clear execute after failure was already reported (Q12-10, Q14-09, Q15-03).
    func clearAsync(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        let effectiveTimeout = max(0.05, timeout)
        let deadline = Date().addingTimeInterval(effectiveTimeout)
        guard let fileURL else {
            lock.lock()
            let clearBoundaryRev = nextRecordRevision
            let surviving = uncommittedAdditions.filter { $0.revision > clearBoundaryRev }
            values = surviving.map(\.incident)
            uncommittedAdditions = surviving
            needsHistoryRecovery = false
            _unavailable = false
            lock.unlock()
            DispatchQueue.main.async { completion(true) }
            return
        }
        let attempt = ClearAttemptState(completion: completion)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + effectiveTimeout)
        timer.setEventHandler { [weak self] in
            if let cb = attempt.expireIfPending() {
                self?.lock.lock()
                self?._unavailable = true
                if let self {
                    for w in self.clearDrainWaiters { w.hadFailure = true }
                }
                self?.lock.unlock()
                DispatchQueue.main.async { cb(false) }
            }
        }
        attempt.attachTimer(timer)

        // Atomically sample `clearBoundaryRev` and enqueue `clearOnQueue` under `lock` so every
        // subsequent `record` (revision > clearBoundaryRev) strictly executes AFTER the clear (Q15-03).
        lock.lock()
        let clearBoundaryRev = nextRecordRevision
        pendingClearCount += 1
        persistQueue.async { [weak self] in
            guard let self else {
                if let cb = attempt.settle(false) {
                    DispatchQueue.main.async { cb(false) }
                }
                return
            }
            var clearSucceeded = false
            defer {
                self.recordClearFinished(succeeded: clearSucceeded)
            }
            if attempt.isExpiredOrSettled || Date() >= deadline {
                if let cb = attempt.settle(false) {
                    self.lock.lock()
                    self._unavailable = true
                    self.lock.unlock()
                    DispatchQueue.main.async { cb(false) }
                }
                return
            }
            let ok = self.clearOnQueue(
                fileURL: fileURL,
                clearBoundaryRev: clearBoundaryRev,
                deadline: deadline,
                attempt: attempt
            )
            clearSucceeded = ok
            if let cb = attempt.settle(ok) {
                DispatchQueue.main.async { cb(ok) }
            }
        }
        lock.unlock()
        timer.resume()
    }

    /// Clears persisted error history atomically under the cross-process file lock.
    /// Writes the empty snapshot FIRST and publishes cleared in-memory state ONLY after replacement succeeds (H10-22, Q11-08, Q15-03).
    @discardableResult
    func clear() -> Bool {
        guard let fileURL else {
            lock.lock()
            let clearBoundaryRev = nextRecordRevision
            let surviving = uncommittedAdditions.filter { $0.revision > clearBoundaryRev }
            values = surviving.map(\.incident)
            uncommittedAdditions = surviving
            needsHistoryRecovery = false
            _unavailable = false
            lock.unlock()
            return true
        }
        let sem = DispatchSemaphore(value: 0)
        var cleared = false
        // Enqueue under `lock` without waiting synchronously while holding `lock` (Q15-03).
        lock.lock()
        let clearBoundaryRev = nextRecordRevision
        persistQueue.async { [weak self] in
            defer { sem.signal() }
            guard let self else { return }
            cleared = self.clearOnQueue(fileURL: fileURL, clearBoundaryRev: clearBoundaryRev, deadline: nil, attempt: nil)
        }
        lock.unlock()
        sem.wait()
        return cleared
    }

    private func clearOnQueue(
        fileURL: URL,
        clearBoundaryRev: UInt64,
        deadline: Date?,
        attempt: ClearAttemptState?
    ) -> Bool {
        do {
            let emptyData = try JSONEncoder().encode([ErrorIncident]())
            var didCommit = false
            try Self.withCrossProcessFileLock(for: fileURL, deadline: deadline) {
                if let attempt, let deadline {
                    guard attempt.tryClaimCommit(before: deadline) else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                    }
                }
                beforeWriteForTesting?()
                try PrivateFileWriter.writeAtomic(emptyData, to: fileURL)
                didCommit = true
            }
            guard didCommit else { return false }
            lock.lock()
            let surviving = uncommittedAdditions.filter { $0.revision > clearBoundaryRev }
            values = surviving.map(\.incident)
            uncommittedAdditions = surviving
            needsHistoryRecovery = false
            _unavailable = false
            let followUpMaxRev = surviving.map(\.revision).max()
            if let followUpMaxRev {
                persistQueue.async { [weak self] in
                    _ = self?.persistOnDiskWorker(maxRevision: followUpMaxRev)
                }
            }
            lock.unlock()
            return true
        } catch {
            lock.lock()
            _unavailable = true
            lock.unlock()
            return false
        }
    }

    /// Cross-process locked disk-reload merge applying ONLY this instance's uncommitted additions
    /// up to `maxRevision` and acknowledging strictly the captured `(UUID, revision)` pairs so an
    /// earlier worker never sweeps post-Clear records out of `uncommittedAdditions` and an older
    /// write never drops newer supplemental diagnostics for the same incident UUID (Q11-08, Q11-16, Q12-09, Q13-01, Q14-09).
    @discardableResult
    private func persistOnDiskWorker(maxRevision: UInt64) -> Bool {
        guard let fileURL else { return true }
        lock.lock()
        let additionsToCommit = uncommittedAdditions.filter { $0.revision <= maxRevision }
        lock.unlock()
        if additionsToCommit.isEmpty { return true }

        let lockTimeout = ordinaryWriteLockTimeoutForTesting ?? Self.defaultOrdinaryWriteLockTimeout
        do {
            let committedResult: [ErrorIncident]? = try Self.withCrossProcessFileLock(for: fileURL, timeout: lockTimeout) {
                var merged: [ErrorIncident]
                switch Self.loadHistory(from: fileURL) {
                case .loaded(let recovered):
                    merged = recovered
                case .absent:
                    merged = []
                case .unreadableOrInvalid:
                    // Keep new events in memory without overwriting the unreadable pre-existing file (Q9-07).
                    return nil
                }
                for entry in additionsToCommit {
                    merged.removeAll { $0.id == entry.incident.id }
                    merged.append(entry.incident)
                }
                while merged.count > 100 { merged.removeFirst() }
                var data = try JSONEncoder().encode(merged)
                while data.count > 65536, !merged.isEmpty {
                    merged.removeFirst()
                    data = try JSONEncoder().encode(merged)
                }
                beforeWriteForTesting?()
                try PrivateFileWriter.writeAtomic(data, to: fileURL)
                return merged
            }

            guard let persistedValues = committedResult else {
                lock.lock()
                needsHistoryRecovery = true
                _unavailable = true
                lock.unlock()
                return false
            }

            var committedRevisionByID: [UUID: UInt64] = [:]
            for entry in additionsToCommit {
                committedRevisionByID[entry.incident.id] = entry.revision
            }
            lock.lock()
            uncommittedAdditions.removeAll { committedRevisionByID[$0.incident.id] == $0.revision }
            var liveValues = persistedValues
            for newer in uncommittedAdditions {
                liveValues.removeAll { $0.id == newer.incident.id }
                liveValues.append(newer.incident)
            }
            while liveValues.count > 100 { liveValues.removeFirst() }
            values = liveValues
            needsHistoryRecovery = false
            _unavailable = false
            lock.unlock()
            return true
        } catch {
            lock.lock()
            _unavailable = true
            lock.unlock()
            return false
        }
    }
}

struct IncidentFeedbackRequest: Codable {
    let incident: ErrorIncident
    let includeDiagnostics: Bool
    let notes: String
    var review = false
    var materialReview: Bool?
    var sample: String?
    var followUp: Bool?
    var transferToken: UUID?
    var includeDocument: Bool?
    /// Retry-stable logical operation identity so a delayed XPC handoff plus retry coalesces
    /// cleanly in the broker and host without creating duplicate editors (Q14-06).
    var operationID: UUID?
    /// Whether the user has reply tracking enabled when launching a direct GitHub issue form (Q16-11).
    var trackReplies: Bool?
    /// Optional validated sample provenance metadata carried by sample-only `materialReview` handoffs
    /// without including full document bytes or filesystem paths (Q22-42).
    var sourceFormat: FeedbackDocumentFormat?
    var windowScope: FeedbackPreviewWindowScope?
    var startLineOffset: Int?
    var startLineUnknown: Bool?
    /// Bounded allowlisted reason when a Quick Look review handoff could not carry its original
    /// document excerpt (e.g. `"excerptExpired"` after 100+ renderer errors — Q30-18).
    var materialUnavailableReason: String?
    /// QS-02: True when `notes` still holds untouched auto-generated default summary text so
    /// toggling diagnostics in the host review window regenerates the summary cleanly.
    var notesAreAutoGeneratedDefault: Bool?
    static func decode(_ data: Data) -> IncidentFeedbackRequest? {
        guard data.count <= 16384, let request = try? JSONDecoder().decode(Self.self, from: data),
              request.incident.isValid, request.notes.utf8.count <= 8000,
              (request.sample?.utf8.count ?? 0) <= 6000, request.sample == nil || request.materialReview == true else { return nil }
        if let offset = request.startLineOffset, (offset < 0 || offset > 100_000_000) {
            return nil
        }
        let hasSampleMeta = request.sourceFormat != nil || request.windowScope != nil
            || request.startLineOffset != nil || request.startLineUnknown != nil
        if hasSampleMeta && request.materialReview != true {
            return nil
        }
        if let reason = request.materialUnavailableReason {
            guard reason == "excerptExpired", (request.review || request.materialReview == true) else {
                return nil
            }
        }
        return request
    }
    var hostURL: URL? {
        guard let data = try? JSONEncoder().encode(self), data.count <= 16384 else { return nil }
        var components = URLComponents(); components.scheme = "markdownpreview"; components.host = "report-error"
        components.queryItems = [URLQueryItem(name: "payload", value: data.base64EncodedString())]
        return components.url
    }
}

enum BrokerLaunchStatus: Int {
    case failed = 0
    case confirmed = 1
    case unconfirmed = 2
    /// Browser launched successfully, but reply-tracking registration failed or saturated and is
    /// retained for independent retry without re-launching GitHub (Q22-38).
    case confirmedTrackingPending = 3
}

/// Coalesces in-flight and recently succeeded broker handoffs keyed by `operationID` so an XPC
/// client timeout followed by a retry never launches duplicate host editors or GitHub tabs (Q14-06).
final class FeedbackHandoffBrokerCoordinator {
    static let shared = FeedbackHandoffBrokerCoordinator()

    private enum State {
        case inFlight(attemptID: UUID, startedAt: Date, waiters: [(BrokerLaunchStatus) -> Void], leaseTimer: DispatchWorkItem?)
        case unconfirmedExpired(attemptID: UUID, expiredAt: Date)
        case succeeded(Date)
    }

    private let lock = NSLock()
    private var states: [UUID: State] = [:]
    private let ttl: TimeInterval
    private let inFlightLeaseTimeout: TimeInterval
    private let maxWaitersPerOperation = 16
    private let leaseQueue = DispatchQueue(label: "com.xykong.Markdown.BrokerLease", qos: .utility)

    init(ttl: TimeInterval = 300, inFlightLeaseTimeout: TimeInterval = 12.0) {
        self.ttl = ttl
        self.inFlightLeaseTimeout = max(0.05, inFlightLeaseTimeout)
    }

    internal var retainedWaiterCountForTesting: Int {
        lock.lock()
        defer { lock.unlock() }
        return states.values.reduce(0) { sum, state in
            if case .inFlight(_, _, let waiters, _) = state { return sum + waiters.count }
            return sum
        }
    }

    func dispatch(
        operationID: UUID?,
        reply: @escaping (Bool) -> Void,
        perform: (@escaping (Bool) -> Void) -> Void
    ) {
        dispatchWithStatus(operationID: operationID, reply: { status in
            reply(status == .confirmed)
        }, perform: perform)
    }

    /// Coordinates feedback handoffs with three-state delivery confirmation so broker lease expiry
    /// and retries during an unconfirmed window reply `.unconfirmed` rather than definitive `.failed`,
    /// preserving operationID deduplication until late settlement confirms or TTL expires (Q18-06).
    func dispatchWithStatus(
        operationID: UUID?,
        reply: @escaping (BrokerLaunchStatus) -> Void,
        perform: (@escaping (Bool) -> Void) -> Void
    ) {
        guard let operationID else {
            perform { ok in reply(ok ? .confirmed : .failed) }
            return
        }
        let now = Date()
        lock.lock()
        pruneExpiredLocked(now: now)
        if let existing = states[operationID] {
            switch existing {
            case .inFlight(let attemptID, let startedAt, var waiters, let timer):
                // Bound waiter retention and expire overdue in-flight attempts cleanly (Q17-11, Q18-06).
                if now.timeIntervalSince(startedAt) >= inFlightLeaseTimeout {
                    timer?.cancel()
                    states[operationID] = .unconfirmedExpired(attemptID: attemptID, expiredAt: now)
                    pruneExpiredLocked(now: now)
                    lock.unlock()
                    for waiter in waiters { waiter(.unconfirmed) }
                    reply(.unconfirmed)
                    return
                }
                guard waiters.count < maxWaitersPerOperation else {
                    lock.unlock()
                    reply(.unconfirmed)
                    return
                }
                waiters.append(reply)
                states[operationID] = .inFlight(attemptID: attemptID, startedAt: startedAt, waiters: waiters, leaseTimer: timer)
                lock.unlock()
                return
            case .unconfirmedExpired(_, let expiredAt) where now.timeIntervalSince(expiredAt) <= ttl:
                // Bounded deduplication record after an unanswered launch: never auto-relaunch a
                // potentially duplicated host open, and report `.unconfirmed` so caller keeps opID (Q17-11, Q18-06).
                lock.unlock()
                reply(.unconfirmed)
                return
            case .succeeded(let completedAt) where now.timeIntervalSince(completedAt) <= ttl:
                lock.unlock()
                reply(.confirmed)
                return
            case .unconfirmedExpired, .succeeded:
                states.removeValue(forKey: operationID)
            }
        }
        let attemptID = UUID()
        let leaseTimer = DispatchWorkItem { [weak self] in
            self?.expireInFlightAttempt(operationID: operationID, attemptID: attemptID)
        }
        states[operationID] = .inFlight(attemptID: attemptID, startedAt: now, waiters: [reply], leaseTimer: leaseTimer)
        lock.unlock()
        leaseQueue.asyncAfter(deadline: .now() + inFlightLeaseTimeout, execute: leaseTimer)

        perform { [weak self] ok in
            guard let self else {
                return
            }
            self.lock.lock()
            guard let current = self.states[operationID] else {
                self.lock.unlock()
                return
            }
            switch current {
            case .inFlight(let activeAttemptID, _, let pending, let timer) where activeAttemptID == attemptID:
                timer?.cancel()
                if ok {
                    self.states[operationID] = .succeeded(Date())
                    self.pruneExpiredLocked(now: Date())
                } else {
                    self.states.removeValue(forKey: operationID)
                }
                self.lock.unlock()
                let status: BrokerLaunchStatus = ok ? .confirmed : .failed
                for waiter in pending {
                    waiter(status)
                }
            case .unconfirmedExpired(let expiredAttemptID, _) where expiredAttemptID == attemptID:
                // Late settlement for an already-retired attempt: promote on confirmed success, or
                // REMOVE the expired entry on a definitive failure so an immediate retry can launch
                // instead of being blocked on `.unconfirmed` for up to 5 minutes (Q17-11, Q22-37).
                if ok {
                    self.states[operationID] = .succeeded(Date())
                } else {
                    self.states.removeValue(forKey: operationID)
                }
                self.pruneExpiredLocked(now: Date())
                self.lock.unlock()
            default:
                // Belongs to a retired attempt superseded by a newer operation: ignore completely.
                self.lock.unlock()
            }
        }
    }

    private func expireInFlightAttempt(operationID: UUID, attemptID: UUID) {
        let now = Date()
        lock.lock()
        guard case .inFlight(let activeAttemptID, _, let waiters, let timer) = states[operationID],
              activeAttemptID == attemptID else {
            lock.unlock()
            return
        }
        timer?.cancel()
        states[operationID] = .unconfirmedExpired(attemptID: attemptID, expiredAt: now)
        pruneExpiredLocked(now: now)
        lock.unlock()
        for waiter in waiters {
            waiter(.unconfirmed)
        }
    }

    private func pruneExpiredLocked(now: Date) {
        let cutoff = now.addingTimeInterval(-ttl)
        states = states.filter { _, state in
            switch state {
            case .inFlight: return true
            case .unconfirmedExpired(_, let date): return date > cutoff
            case .succeeded(let date): return date > cutoff
            }
        }
        if states.count > 100 {
            let terminal = states.compactMap { id, state -> (UUID, Date)? in
                switch state {
                case .succeeded(let date): return (id, date)
                case .unconfirmedExpired(_, let date): return (id, date)
                case .inFlight: return nil
                }
            }.sorted { $0.1 < $1.1 }
            for (id, _) in terminal.prefix(max(0, states.count - 100)) {
                states.removeValue(forKey: id)
            }
        }
    }
}

/// Independent tracking outcome for direct GitHub feedback launches (Q22-38).
enum DirectFeedbackTrackingOutcome: Equatable {
    case notRequested
    case pending
    case persisted
    case failed
}

/// Shared broker operation for direct prefilled GitHub feedback forms (Q17-12, Q17-15, Q22-38):
/// keeps ONLY workspace URL opening on the main queue, moves optional ID-only tracking marker
/// persistence onto a dedicated bounded I/O queue so holding `transfer.lock` never stalls unrelated
/// broker launches (e.g. Find), tracks launch and registration independently, and retains failed
/// or queue-saturated registrations for idempotent retry without re-launching GitHub.
final class DirectFeedbackIssueLauncher {
    static let shared = DirectFeedbackIssueLauncher()
    private let registrationIOQueue: DispatchQueue
    private let openerQueue: DispatchQueue
    private let coordinator: FeedbackHandoffBrokerCoordinator
    private let pendingLock = NSLock()
    private var pendingRegistrationCount = 0
    private let maxPendingRegistrations: Int
    private var trackingStates: [UUID: DirectFeedbackTrackingOutcome] = [:]
    private var trackingStateOrder: [UUID] = []
    private var failedRegistrations: [UUID: PendingDirectFeedbackRegistration] = [:]
    private var failedRegistrationOrder: [UUID] = []
    /// Bounded wait for marker persistence before settling launch status so prompt persistence
    /// failures report `.confirmedTrackingPending` without stalling unrelated broker launches (Q23-17).
    var markerWaitTimeoutForTesting: TimeInterval?
    private let defaultMarkerWaitTimeout: TimeInterval = 0.5
    /// Bounded independent background retries for failed tracking registrations (Q23-17).
    var maxAutoRetryAttempts: Int = 3
    var autoRetryDelayForTesting: TimeInterval?
    private let defaultAutoRetryDelay: TimeInterval = 2.0
    private var autoRetryAttemptsByIncident: [UUID: Int] = [:]
    private var autoRetryTimer: DispatchWorkItem?
    private var autoRetryScheduled = false
    /// Incidents currently reserved or executing on `registrationIOQueue` across fresh launches,
    /// automatic retries, manual retries, and opportunistic drains so concurrent callers never
    /// enqueue redundant writes for the same incident (Q26-13).
    private var inFlightRegistrationIncidents: Set<UUID> = []
    /// Waiters attached to an already-in-flight registration attempt for the same incident, keyed
    /// by unique waiter ID so timed-out retries unregister and release their reply closures
    /// immediately while a stalled write remains blocked (Q26-13, Q27-10).
    private struct InFlightIncidentWaiter {
        let id: UUID
        let callback: (Bool) -> Void
    }
    private var inFlightWaitersByIncident: [UUID: [InFlightIncidentWaiter]] = [:]
    internal var inFlightWaiterCountForTesting: Int {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return inFlightWaitersByIncident.values.reduce(0) { $0 + $1.count }
    }
    /// Coalescing state for `retryPendingRegistrations` so repeated direct opens during slow
    /// storage share a single bounded drain pass instead of piling up duplicate snapshots (Q26-13).
    private var retryDrainInFlight = false
    private var retryDrainNeeded = false
    private var retryDrainNextWaiters: [(persistMarker: (PendingDirectFeedbackRegistration) -> Bool, completion: ((_ persistedCount: Int, _ remainingFailedCount: Int) -> Void)?)] = []

    init(
        coordinator: FeedbackHandoffBrokerCoordinator = .shared,
        registrationIOQueue: DispatchQueue = DispatchQueue(label: "com.xykong.Markdown.DirectFeedbackRegistrationIO", qos: .utility),
        openerQueue: DispatchQueue = .main,
        maxPendingRegistrations: Int = 64
    ) {
        self.coordinator = coordinator
        self.registrationIOQueue = registrationIOQueue
        self.openerQueue = openerQueue
        self.maxPendingRegistrations = max(1, maxPendingRegistrations)
    }

    func trackingState(for incidentID: UUID) -> DirectFeedbackTrackingOutcome? {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return trackingStates[incidentID]
    }

    var pendingFailedRegistrationCount: Int {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return failedRegistrations.count
    }

    internal var autoRetryAttemptCountForTesting: Int {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return autoRetryAttemptsByIncident.count
    }

    private func recordTrackingStateLocked(_ state: DirectFeedbackTrackingOutcome, for incidentID: UUID) {
        if trackingStates[incidentID] == nil {
            trackingStateOrder.append(incidentID)
            if trackingStateOrder.count > 128 {
                let evicted = trackingStateOrder.removeFirst()
                trackingStates.removeValue(forKey: evicted)
                if failedRegistrations[evicted] == nil {
                    autoRetryAttemptsByIncident.removeValue(forKey: evicted)
                }
            }
        }
        trackingStates[incidentID] = state
    }

    private func recordFailedRegistrationLocked(_ reg: PendingDirectFeedbackRegistration) {
        if failedRegistrations[reg.incidentID] == nil {
            failedRegistrationOrder.append(reg.incidentID)
            if failedRegistrationOrder.count > 64 {
                let evicted = failedRegistrationOrder.removeFirst()
                failedRegistrations.removeValue(forKey: evicted)
                // R43 F-10: Evict the retry budget entry alongside its discarded failed registration
                // so retry counters stay bounded and a reintroduced incident gets a fresh budget.
                autoRetryAttemptsByIncident.removeValue(forKey: evicted)
            }
        }
        failedRegistrations[reg.incidentID] = reg
        recordTrackingStateLocked(.failed, for: reg.incidentID)
    }

    private func scheduleAutoRetryLocked(persistMarker: @escaping (PendingDirectFeedbackRegistration) -> Bool) {
        guard !autoRetryScheduled else { return }
        let eligibleAttempts = failedRegistrationOrder.compactMap { id -> Int? in
            guard failedRegistrations[id] != nil else { return nil }
            let count = autoRetryAttemptsByIncident[id] ?? 0
            return count < maxAutoRetryAttempts ? count : nil
        }
        guard let minAttempts = eligibleAttempts.min() else { return }
        autoRetryScheduled = true
        let baseDelay = max(0.01, autoRetryDelayForTesting ?? defaultAutoRetryDelay)
        let delay = min(30.0, baseDelay * pow(2.0, Double(minAttempts)))
        let work = DispatchWorkItem { [weak self] in
            self?.runAutoRetryPass(persistMarker: persistMarker)
        }
        autoRetryTimer = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func removeInFlightWaiter(id waiterID: UUID, for incidentID: UUID) {
        pendingLock.lock()
        if var list = inFlightWaitersByIncident[incidentID] {
            list.removeAll { $0.id == waiterID }
            if list.isEmpty {
                inFlightWaitersByIncident.removeValue(forKey: incidentID)
            } else {
                inFlightWaitersByIncident[incidentID] = list
            }
        }
        pendingLock.unlock()
    }

    private func notifyIncidentWaiters(_ waiters: [InFlightIncidentWaiter], persisted: Bool) {
        for waiter in waiters {
            waiter.callback(persisted)
        }
    }

    private func completeIncidentWriteLocked(
        incidentID: UUID,
        registration: PendingDirectFeedbackRegistration,
        persisted: Bool,
        persistMarker: @escaping (PendingDirectFeedbackRegistration) -> Bool,
        scheduleAutoRetryOnFailure: Bool
    ) -> [InFlightIncidentWaiter] {
        inFlightRegistrationIncidents.remove(incidentID)
        let waiters = inFlightWaitersByIncident.removeValue(forKey: incidentID) ?? []
        if persisted {
            failedRegistrations.removeValue(forKey: incidentID)
            failedRegistrationOrder.removeAll { $0 == incidentID }
            autoRetryAttemptsByIncident.removeValue(forKey: incidentID)
            recordTrackingStateLocked(.persisted, for: incidentID)
        } else {
            recordFailedRegistrationLocked(registration)
            if scheduleAutoRetryOnFailure {
                scheduleAutoRetryLocked(persistMarker: persistMarker)
            }
        }
        return waiters
    }

    private func runAutoRetryPass(persistMarker: @escaping (PendingDirectFeedbackRegistration) -> Bool) {
        let candidateIDs: [UUID] = {
            pendingLock.lock()
            defer { pendingLock.unlock() }
            autoRetryScheduled = false
            autoRetryTimer = nil
            guard pendingRegistrationCount < maxPendingRegistrations else {
                scheduleAutoRetryLocked(persistMarker: persistMarker)
                return []
            }
            let eligible = failedRegistrationOrder.filter { id in
                guard failedRegistrations[id] != nil,
                      trackingStates[id] != .persisted,
                      !inFlightRegistrationIncidents.contains(id),
                      (autoRetryAttemptsByIncident[id] ?? 0) < maxAutoRetryAttempts else { return false }
                return true
            }
            guard !eligible.isEmpty else { return [] }
            pendingRegistrationCount += 1
            return eligible
        }()
        guard !candidateIDs.isEmpty else { return }
        registrationIOQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.pendingLock.lock()
                self.pendingRegistrationCount = max(0, self.pendingRegistrationCount - 1)
                self.scheduleAutoRetryLocked(persistMarker: persistMarker)
                self.pendingLock.unlock()
            }
            for id in candidateIDs {
                let regToWrite: PendingDirectFeedbackRegistration? = {
                    self.pendingLock.lock()
                    defer { self.pendingLock.unlock() }
                    guard let reg = self.failedRegistrations[id],
                          self.trackingStates[id] != .persisted,
                          !self.inFlightRegistrationIncidents.contains(id),
                          (self.autoRetryAttemptsByIncident[id] ?? 0) < self.maxAutoRetryAttempts else {
                        return nil
                    }
                    self.autoRetryAttemptsByIncident[id, default: 0] += 1
                    self.inFlightRegistrationIncidents.insert(id)
                    return reg
                }()
                guard let reg = regToWrite else { continue }
                let ok = persistMarker(reg)
                let waiters: [InFlightIncidentWaiter] = {
                    self.pendingLock.lock()
                    defer { self.pendingLock.unlock() }
                    return self.completeIncidentWriteLocked(
                        incidentID: id,
                        registration: reg,
                        persisted: ok,
                        persistMarker: persistMarker,
                        scheduleAutoRetryOnFailure: false
                    )
                }()
                self.notifyIncidentWaiters(waiters, persisted: ok)
            }
        }
    }

    private func retrySingleRegistration(
        incidentID: UUID,
        persistMarker: @escaping (PendingDirectFeedbackRegistration) -> Bool,
        waitTimeout: TimeInterval,
        completion: @escaping (Bool) -> Void
    ) {
        let finishLock = NSLock()
        var pendingCompletion: ((Bool) -> Void)? = completion
        let finishOnce: (Bool) -> Void = { persisted in
            finishLock.lock()
            let cb = pendingCompletion
            pendingCompletion = nil
            finishLock.unlock()
            cb?(persisted)
        }
        let waiterID = UUID()
        let action: (shouldEnqueue: Bool, attachedWaiter: Bool, immediateResult: Bool?, reg: PendingDirectFeedbackRegistration?) = {
            pendingLock.lock()
            defer { pendingLock.unlock() }
            if trackingStates[incidentID] == .persisted {
                return (false, false, true, nil)
            }
            if inFlightRegistrationIncidents.contains(incidentID) {
                let existingWaiters = inFlightWaitersByIncident[incidentID] ?? []
                guard existingWaiters.count < maxPendingRegistrations else {
                    return (false, false, false, nil)
                }
                inFlightWaitersByIncident[incidentID, default: []].append(
                    InFlightIncidentWaiter(id: waiterID, callback: finishOnce)
                )
                return (false, true, nil, nil)
            }
            guard let reg = failedRegistrations[incidentID] else {
                return (false, false, false, nil)
            }
            guard pendingRegistrationCount < maxPendingRegistrations else {
                scheduleAutoRetryLocked(persistMarker: persistMarker)
                return (false, false, false, nil)
            }
            pendingRegistrationCount += 1
            inFlightRegistrationIncidents.insert(incidentID)
            return (true, false, nil, reg)
        }()
        if let immediate = action.immediateResult {
            finishOnce(immediate)
            return
        }
        let timeoutItem = DispatchWorkItem { [weak self] in
            if action.attachedWaiter {
                self?.removeInFlightWaiter(id: waiterID, for: incidentID)
            }
            finishOnce(false)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + waitTimeout, execute: timeoutItem)
        guard action.shouldEnqueue, let reg = action.reg else {
            return
        }
        registrationIOQueue.async { [weak self] in
            guard let self else {
                timeoutItem.cancel()
                finishOnce(false)
                return
            }
            // Revalidate on the serial queue right before writing so an already-persisted entry
            // is never rewritten (Q26-13).
            let stillNeeded: Bool = {
                self.pendingLock.lock()
                defer { self.pendingLock.unlock() }
                if self.trackingStates[incidentID] == .persisted {
                    self.pendingRegistrationCount = max(0, self.pendingRegistrationCount - 1)
                    self.inFlightRegistrationIncidents.remove(incidentID)
                    return false
                }
                return true
            }()
            if !stillNeeded {
                let waiters: [InFlightIncidentWaiter] = {
                    self.pendingLock.lock()
                    defer { self.pendingLock.unlock() }
                    return self.inFlightWaitersByIncident.removeValue(forKey: incidentID) ?? []
                }()
                timeoutItem.cancel()
                finishOnce(true)
                self.notifyIncidentWaiters(waiters, persisted: true)
                return
            }
            let ok = persistMarker(reg)
            timeoutItem.cancel()
            let waiters: [InFlightIncidentWaiter] = {
                self.pendingLock.lock()
                defer { self.pendingLock.unlock() }
                self.pendingRegistrationCount = max(0, self.pendingRegistrationCount - 1)
                return self.completeIncidentWriteLocked(
                    incidentID: incidentID,
                    registration: reg,
                    persisted: ok,
                    persistMarker: persistMarker,
                    scheduleAutoRetryOnFailure: true
                )
            }()
            finishOnce(ok)
            self.notifyIncidentWaiters(waiters, persisted: ok)
        }
    }

    /// Idempotently retries any previously failed or queue-saturated tracking registrations on
    /// `registrationIOQueue` WITHOUT opening GitHub again, coalescing concurrent drain requests,
    /// reserving each incident across retry paths, and counting queued work against the common
    /// registration bound (Q22-38, Q26-13).
    func retryPendingRegistrations(
        persistMarker: @escaping (PendingDirectFeedbackRegistration) -> Bool = { reg in
            (try? reg.persist()) != nil
        },
        completion: ((_ persistedCount: Int, _ remainingFailedCount: Int) -> Void)? = nil
    ) {
        let decision: (startPass: Bool, immediateRemaining: Int?) = {
            pendingLock.lock()
            defer { pendingLock.unlock() }
            guard !failedRegistrations.isEmpty else {
                return (false, 0)
            }
            if retryDrainInFlight {
                retryDrainNeeded = true
                if retryDrainNextWaiters.count < maxPendingRegistrations {
                    retryDrainNextWaiters.append((persistMarker: persistMarker, completion: completion))
                } else if let completion {
                    let remaining = failedRegistrations.count
                    DispatchQueue.global(qos: .utility).async { completion(0, remaining) }
                }
                return (false, nil)
            }
            guard pendingRegistrationCount < maxPendingRegistrations else {
                return (false, failedRegistrations.count)
            }
            retryDrainInFlight = true
            retryDrainNeeded = false
            pendingRegistrationCount += 1
            return (true, nil)
        }()
        if let immediateRemaining = decision.immediateRemaining {
            completion?(0, immediateRemaining)
            return
        }
        guard decision.startPass else { return }
        executeCoalescedRetryDrainPass(persistMarker: persistMarker, completions: completion.map { [$0] } ?? [])
    }

    private func executeCoalescedRetryDrainPass(
        persistMarker: @escaping (PendingDirectFeedbackRegistration) -> Bool,
        completions: [(_ persistedCount: Int, _ remainingFailedCount: Int) -> Void]
    ) {
        registrationIOQueue.async { [weak self] in
            guard let self else {
                for cb in completions { cb(0, 0) }
                return
            }
            let candidateIDs: [UUID] = {
                self.pendingLock.lock()
                defer { self.pendingLock.unlock() }
                return self.failedRegistrationOrder
            }()
            var persistedCount = 0
            for id in candidateIDs {
                let regToWrite: PendingDirectFeedbackRegistration? = {
                    self.pendingLock.lock()
                    defer { self.pendingLock.unlock() }
                    guard let reg = self.failedRegistrations[id],
                          self.trackingStates[id] != .persisted,
                          !self.inFlightRegistrationIncidents.contains(id) else {
                        return nil
                    }
                    self.inFlightRegistrationIncidents.insert(id)
                    return reg
                }()
                guard let reg = regToWrite else { continue }
                let ok = persistMarker(reg)
                if ok { persistedCount += 1 }
                let waiters: [InFlightIncidentWaiter] = {
                    self.pendingLock.lock()
                    defer { self.pendingLock.unlock() }
                    return self.completeIncidentWriteLocked(
                        incidentID: id,
                        registration: reg,
                        persisted: ok,
                        persistMarker: persistMarker,
                        scheduleAutoRetryOnFailure: false
                    )
                }()
                self.notifyIncidentWaiters(waiters, persisted: ok)
            }
            let followUp: (
                remaining: Int,
                runNext: Bool,
                nextPersist: ((PendingDirectFeedbackRegistration) -> Bool)?,
                nextCompletions: [(_ persistedCount: Int, _ remainingFailedCount: Int) -> Void],
                droppedCompletions: [(_ persistedCount: Int, _ remainingFailedCount: Int) -> Void]
            ) = {
                self.pendingLock.lock()
                defer { self.pendingLock.unlock() }
                self.pendingRegistrationCount = max(0, self.pendingRegistrationCount - 1)
                let remaining = self.failedRegistrations.count
                let queued = self.retryDrainNextWaiters
                self.retryDrainNextWaiters.removeAll()
                let wantsAgain = self.retryDrainNeeded
                self.retryDrainNeeded = false
                if wantsAgain && remaining > 0 && self.pendingRegistrationCount < self.maxPendingRegistrations {
                    self.pendingRegistrationCount += 1
                    let nextPersist = queued.last?.persistMarker ?? persistMarker
                    return (remaining, true, nextPersist, queued.compactMap(\.completion), [])
                }
                self.retryDrainInFlight = false
                return (remaining, false, nil, [], queued.compactMap(\.completion))
            }()
            for cb in completions {
                cb(persistedCount, followUp.remaining)
            }
            for cb in followUp.droppedCompletions {
                cb(0, followUp.remaining)
            }
            if followUp.runNext, let nextPersist = followUp.nextPersist {
                self.executeCoalescedRetryDrainPass(persistMarker: nextPersist, completions: followUp.nextCompletions)
            }
        }
    }

    /// Marker-only reply-tracking registration path that NEVER invokes the browser opener (Q24-12).
    /// Decodes the self-contained registration payload so it works even after broker restart or
    /// coordinator TTL expiry, and persists idempotently on `registrationIOQueue`.
    func registerTrackingOnlyWithStatus(
        registrationData: Data,
        persistMarker: @escaping (PendingDirectFeedbackRegistration) -> Bool = { reg in
            (try? reg.persist()) != nil
        },
        reply: @escaping (BrokerLaunchStatus) -> Void
    ) {
        guard let registration = PendingDirectFeedbackRegistration.decode(registrationData) else {
            reply(.failed)
            return
        }
        let incidentID = registration.incidentID
        let waitTimeout = max(0.01, markerWaitTimeoutForTesting ?? defaultMarkerWaitTimeout)
        let finishLock = NSLock()
        var pendingReply: ((BrokerLaunchStatus) -> Void)? = reply
        let finishOnce: (BrokerLaunchStatus) -> Void = { status in
            finishLock.lock()
            let cb = pendingReply
            pendingReply = nil
            finishLock.unlock()
            cb?(status)
        }
        let waiterID = UUID()
        let mode: (shouldEnqueue: Bool, attachedWaiter: Bool, immediateStatus: BrokerLaunchStatus?) = {
            pendingLock.lock()
            defer { pendingLock.unlock() }
            if trackingStates[incidentID] == .persisted {
                return (false, false, .confirmed)
            }
            if inFlightRegistrationIncidents.contains(incidentID) {
                let existingWaiters = inFlightWaitersByIncident[incidentID] ?? []
                guard existingWaiters.count < maxPendingRegistrations else {
                    return (false, false, .confirmedTrackingPending)
                }
                inFlightWaitersByIncident[incidentID, default: []].append(
                    InFlightIncidentWaiter(id: waiterID) { persisted in
                        finishOnce(persisted ? .confirmed : .confirmedTrackingPending)
                    }
                )
                return (false, true, nil)
            }
            guard pendingRegistrationCount < maxPendingRegistrations else {
                recordFailedRegistrationLocked(registration)
                scheduleAutoRetryLocked(persistMarker: persistMarker)
                return (false, false, .confirmedTrackingPending)
            }
            pendingRegistrationCount += 1
            inFlightRegistrationIncidents.insert(incidentID)
            recordTrackingStateLocked(.pending, for: incidentID)
            return (true, false, nil)
        }()
        if let immediate = mode.immediateStatus {
            finishOnce(immediate)
            return
        }
        let timeoutItem = DispatchWorkItem { [weak self] in
            if mode.attachedWaiter {
                self?.removeInFlightWaiter(id: waiterID, for: incidentID)
            }
            finishOnce(.confirmedTrackingPending)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + waitTimeout, execute: timeoutItem)
        guard mode.shouldEnqueue else {
            return
        }
        registrationIOQueue.async { [weak self] in
            guard let self else {
                timeoutItem.cancel()
                finishOnce(.confirmedTrackingPending)
                return
            }
            let alreadyPersisted: Bool = {
                self.pendingLock.lock()
                defer { self.pendingLock.unlock() }
                if self.trackingStates[incidentID] == .persisted {
                    self.pendingRegistrationCount = max(0, self.pendingRegistrationCount - 1)
                    self.inFlightRegistrationIncidents.remove(incidentID)
                    return true
                }
                return false
            }()
            if alreadyPersisted {
                let waiters: [InFlightIncidentWaiter] = {
                    self.pendingLock.lock()
                    defer { self.pendingLock.unlock() }
                    return self.inFlightWaitersByIncident.removeValue(forKey: incidentID) ?? []
                }()
                timeoutItem.cancel()
                finishOnce(.confirmed)
                self.notifyIncidentWaiters(waiters, persisted: true)
                return
            }
            let persisted = persistMarker(registration)
            let waiters: [InFlightIncidentWaiter] = {
                self.pendingLock.lock()
                defer { self.pendingLock.unlock() }
                self.pendingRegistrationCount = max(0, self.pendingRegistrationCount - 1)
                return self.completeIncidentWriteLocked(
                    incidentID: incidentID,
                    registration: registration,
                    persisted: persisted,
                    persistMarker: persistMarker,
                    scheduleAutoRetryOnFailure: true
                )
            }()
            timeoutItem.cancel()
            finishOnce(persisted ? .confirmed : .confirmedTrackingPending)
            self.notifyIncidentWaiters(waiters, persisted: persisted)
        }
    }

    func launch(
        requestData: Data,
        opener: @escaping (URL) -> Bool,
        persistMarker: @escaping (PendingDirectFeedbackRegistration) -> Bool = { reg in
            (try? reg.persist()) != nil
        },
        onMarkerPersistenceFinished: ((Bool) -> Void)? = nil,
        reply: @escaping (Bool) -> Void
    ) {
        launchWithStatus(
            requestData: requestData,
            opener: opener,
            persistMarker: persistMarker,
            onMarkerPersistenceFinished: onMarkerPersistenceFinished
        ) { status in
            reply(status == .confirmed || status == .confirmedTrackingPending)
        }
    }

    /// Launches a direct prefilled GitHub feedback URL while preserving three-state broker
    /// delivery confirmation (`.confirmed` / `.unconfirmed` / `.failed`) across retries (Q19-04)
    /// and tracking marker persistence as an independent retryable outcome (Q22-38).
    func launchWithStatus(
        requestData: Data,
        opener: @escaping (URL) -> Bool,
        persistMarker: @escaping (PendingDirectFeedbackRegistration) -> Bool = { reg in
            (try? reg.persist()) != nil
        },
        onMarkerPersistenceFinished: ((Bool) -> Void)? = nil,
        reply: @escaping (BrokerLaunchStatus) -> Void
    ) {
        guard let request = IncidentFeedbackRequest.decode(requestData),
              !request.review,
              request.materialReview != true,
              request.followUp != true,
              request.transferToken == nil,
              request.includeDocument != true else {
            reply(.failed)
            return
        }
        let githubURL = request.incident.feedbackURL(
            includeDiagnostics: request.includeDiagnostics,
            notes: request.notes
        )
        let shouldTrack = request.trackReplies != false
        let incidentID = request.incident.id
        let incidentDate = request.incident.date
        let markerWaitTimeout = max(0.01, markerWaitTimeoutForTesting ?? defaultMarkerWaitTimeout)
        let freshOpenLock = NSLock()
        var didPerformFreshOpen = false
        let statusReply: (BrokerLaunchStatus) -> Void = { [weak self] status in
            guard status == .confirmed, shouldTrack, let self else {
                reply(status)
                return
            }
            let tracking = self.trackingState(for: incidentID)
            freshOpenLock.lock()
            let wasFresh = didPerformFreshOpen
            freshOpenLock.unlock()
            if tracking == .failed || tracking == .pending {
                if !wasFresh && tracking == .failed {
                    // Repeated request coalesced with a prior browser open whose tracking failed:
                    // retry marker persistence without opening a second GitHub tab (Q23-17).
                    self.retrySingleRegistration(incidentID: incidentID, persistMarker: persistMarker, waitTimeout: markerWaitTimeout) { persisted in
                        reply(persisted ? .confirmed : .confirmedTrackingPending)
                    }
                    return
                }
                reply(.confirmedTrackingPending)
            } else if !wasFresh && (tracking == .notRequested || tracking == nil) {
                // Q29-19: Replay of an already-opened GitHub form that now requests reply tracking
                // (e.g. after an earlier preference lookup timeout fell back to trackReplies=false)
                // keeps the single browser open and runs tracking-only registration instead of
                // silently returning `.confirmed` with no marker.
                let registration = PendingDirectFeedbackRegistration(
                    incidentID: incidentID,
                    date: incidentDate,
                    createdAt: Date()
                )
                guard let regData = try? JSONEncoder().encode(registration) else {
                    reply(.confirmedTrackingPending)
                    return
                }
                self.registerTrackingOnlyWithStatus(
                    registrationData: regData,
                    persistMarker: persistMarker,
                    reply: reply
                )
            } else {
                reply(.confirmed)
            }
        }
        coordinator.dispatchWithStatus(operationID: request.operationID, reply: statusReply) { [weak self, registrationIOQueue, openerQueue] settle in
            openerQueue.async {
                freshOpenLock.lock()
                didPerformFreshOpen = true
                freshOpenLock.unlock()
                let opened = opener(githubURL)
                guard opened, let self else {
                    settle(opened)
                    return
                }
                if !shouldTrack {
                    self.pendingLock.lock()
                    self.recordTrackingStateLocked(.notRequested, for: incidentID)
                    self.pendingLock.unlock()
                    settle(true)
                    return
                }
                let registration = PendingDirectFeedbackRegistration(
                    incidentID: incidentID,
                    date: incidentDate,
                    createdAt: Date()
                )
                // Persist tracking registration asynchronously on a bounded I/O queue with a
                // short bounded wait before settling so prompt persistence failures surface as
                // `.confirmedTrackingPending` while stalled disk locks still settle promptly (Q17-12, Q23-17).
                let accepted: (enqueue: Bool, alreadyPersisted: Bool, alreadyInFlight: Bool) = {
                    self.pendingLock.lock()
                    defer { self.pendingLock.unlock() }
                    if self.trackingStates[incidentID] == .persisted {
                        return (false, true, false)
                    }
                    if self.inFlightRegistrationIncidents.contains(incidentID) {
                        return (false, false, true)
                    }
                    guard self.pendingRegistrationCount < self.maxPendingRegistrations else {
                        self.recordFailedRegistrationLocked(registration)
                        self.scheduleAutoRetryLocked(persistMarker: persistMarker)
                        return (false, false, false)
                    }
                    self.pendingRegistrationCount += 1
                    self.inFlightRegistrationIncidents.insert(incidentID)
                    self.recordTrackingStateLocked(.pending, for: incidentID)
                    return (true, false, false)
                }()
                if accepted.alreadyPersisted {
                    onMarkerPersistenceFinished?(true)
                    settle(true)
                    return
                }
                if accepted.alreadyInFlight {
                    settle(true)
                    return
                }
                guard accepted.enqueue else {
                    onMarkerPersistenceFinished?(false)
                    settle(true)
                    return
                }
                let settleLock = NSLock()
                var didSettle = false
                let settleOnce = {
                    settleLock.lock()
                    guard !didSettle else { settleLock.unlock(); return }
                    didSettle = true
                    settleLock.unlock()
                    settle(true)
                }
                let waitTimeoutItem = DispatchWorkItem {
                    settleOnce()
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + markerWaitTimeout, execute: waitTimeoutItem)
                registrationIOQueue.async {
                    let alreadyDone: Bool = {
                        self.pendingLock.lock()
                        defer { self.pendingLock.unlock() }
                        if self.trackingStates[incidentID] == .persisted {
                            self.pendingRegistrationCount = max(0, self.pendingRegistrationCount - 1)
                            self.inFlightRegistrationIncidents.remove(incidentID)
                            return true
                        }
                        return false
                    }()
                    if alreadyDone {
                        let waiters: [InFlightIncidentWaiter] = {
                            self.pendingLock.lock()
                            defer { self.pendingLock.unlock() }
                            return self.inFlightWaitersByIncident.removeValue(forKey: incidentID) ?? []
                        }()
                        waitTimeoutItem.cancel()
                        settleOnce()
                        onMarkerPersistenceFinished?(true)
                        self.notifyIncidentWaiters(waiters, persisted: true)
                        return
                    }
                    let persisted = persistMarker(registration)
                    let waiters: [InFlightIncidentWaiter] = {
                        self.pendingLock.lock()
                        defer { self.pendingLock.unlock() }
                        self.pendingRegistrationCount = max(0, self.pendingRegistrationCount - 1)
                        return self.completeIncidentWriteLocked(
                            incidentID: incidentID,
                            registration: registration,
                            persisted: persisted,
                            persistMarker: persistMarker,
                            scheduleAutoRetryOnFailure: true
                        )
                    }()
                    waitTimeoutItem.cancel()
                    settleOnce()
                    onMarkerPersistenceFinished?(persisted)
                    self.notifyIncidentWaiters(waiters, persisted: persisted)
                }
            }
        }
    }
}

/// Shared safe allowlist for Quick Look diagnostic summary fields between `QuickLookRegistration`
/// and `IncidentQuickLookCheck.sanitize` so incomplete queries, unknown counts, and path-free
/// pending-ledger states survive contextual reporting while excluding paths and editor IDs (H-14).
enum QuickLookDiagnosticAllowlist {
    static let registrationQueries: Set<String> = ["failed", "incomplete"]
    static let booleanOrUnknown: Set<String> = ["true", "false", "unknown"]
    static let savedOrderStates: Set<String> = ["true", "false", "absent", "unreadable"]
    static let electionStates: Set<String> = ["enabled", "disabled", "default", "absent", "unmatched", "ambiguous", "unknown"]
    static let pendingLedgerStates: Set<String> = ["none", "active", "committed", "unreadable", "unsupported"]
    static let signatures: Set<String> = ["valid", "invalid", "timeout", "launch-failed"]
    static let verifiedProbeOutcomes: Set<String> = ["rendered", "unconfirmed"]

    static func isAllowedCountOrUnknown(_ value: String) -> Bool {
        if value == "unknown" { return true }
        return Int(value).map { (0...10000).contains($0) } ?? false
    }
}

struct IncidentQuickLookCheck: Codable {
    let date: Date
    let fields: [String: String]
    static func sanitize(_ fields: [String: String]) -> [String: String] {
        fields.filter { key, value in
            switch key {
            case "registeredCopies", "otherRegisteredCopies": return QuickLookDiagnosticAllowlist.isAllowedCountOrUnknown(value)
            case "installedCopyRegistered", "installedCopyEnabled": return QuickLookDiagnosticAllowlist.booleanOrUnknown.contains(value)
            case "installedCopyElection": return QuickLookDiagnosticAllowlist.electionStates.contains(value)
            case "firstInSavedOrder": return QuickLookDiagnosticAllowlist.savedOrderStates.contains(value)
            case "signature": return QuickLookDiagnosticAllowlist.signatures.contains(value)
            case "registrationQuery": return QuickLookDiagnosticAllowlist.registrationQueries.contains(value)
            case "pendingRepairLedger": return QuickLookDiagnosticAllowlist.pendingLedgerStates.contains(value)
            case "extensionVersion", "lastExplicitPreviewTestVersion", "lastVerifiedPreviewTestVersion": return value == "unknown" || ErrorIncident.cleanEnvironment(["appVersion": value])["appVersion"] != nil
            case "lastExplicitPreviewTest": return ErrorIncident.allowedProbeOutcomes.contains(value)
            case "lastVerifiedPreviewTest": return QuickLookDiagnosticAllowlist.verifiedProbeOutcomes.contains(value)
            case "lastExplicitPreviewTestAt", "lastVerifiedPreviewTestAt": return value.utf8.count <= 40 && ISO8601DateFormatter().date(from: value) != nil
            case "actualFinderProvider": return value == "unknown-registration-is-not-runtime-proof"
            default: return false
            }
        }
    }
    var isValid: Bool { fields == Self.sanitize(fields) && (-62135596800...253402300799).contains(date.timeIntervalSince1970) }
}

extension PreviewLimitNotice {
    enum Recovery: Equatable {
        case openInApp, follow, revealInFinder
    }

    static let openInAppGuidance = "Open the document in FluxMarkdown to read beyond the preview limits."
    static let revealTitle = "Reveal in Finder"
    static let revealGuidance = "The file is too large to open in FluxMarkdown. Reveal it in Finder to open it with another editor."
    static let copyPNGFallbackGuidance = "Direct saving is unavailable for this oversized preview. You can copy this diagram as PNG instead."

    static func recovery(for kind: FailureKind, followAvailable: Bool, isBeyondAppLimit: Bool = false) -> Recovery {
        if kind == .previewLimitBeyondApp || (kind == .previewLimit && isBeyondAppLimit) {
            return followAvailable ? .follow : .revealInFinder
        }
        // Any Quick Look recovery (e.g. relative link failure, renderer error, image failure) on a file
        // above the host app's 32 MiB limit must offer Reveal in Finder instead of Open in FluxMarkdown (Q8-06).
        if isBeyondAppLimit {
            return .revealInFinder
        }
        return .openInApp
    }

    /// The incomplete-preview incident; above the app's limit it offers Follow, not the app.
    static func failureKind(fileSize: UInt64) -> FailureKind {
        fileSize > UInt64(BoundedFileReader.documentLimit) ? .previewLimitBeyondApp : .previewLimit
    }
}

/// Source document format preserved in reproduction archives and transfers (Q16-16).
enum FeedbackDocumentFormat: String, Codable, Equatable {
    case markdown
    case mermaid
    case tsv

    static func infer(from url: URL?, displayName: String? = nil) -> Self {
        let rawExt: String
        if let ext = url?.pathExtension, !ext.isEmpty {
            rawExt = ext
        } else if let displayName, !displayName.isEmpty {
            rawExt = (displayName as NSString).pathExtension
        } else {
            rawExt = ""
        }
        switch rawExt.lowercased() {
        case "mmd": return .mermaid
        case "tsv": return .tsv
        default: return .markdown
        }
    }

    var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .mermaid: return "mmd"
        case .tsv: return "tsv"
        }
    }
}

/// Captures whether attached reproduction text represents the full document, a bounded preview
/// excerpt, or an unknown legacy capture whose excerpt scope was not persisted (Q16-16, Q17-10).
enum FeedbackPreviewWindowScope: String, Codable, Equatable {
    case full
    case head
    case tail
    case unknown
}

/// Bulk document snapshots use authenticated XPC and a private one-time file.
/// Only the opaque token and ordinary diagnostic request travel in the app URL.
struct IncidentDocumentTransfer: Codable {
    let request: IncidentFeedbackRequest
    let document: String
    let sample: String?
    let displayName: String
    /// Optional source format & preview window metadata preserved across Quick Look -> host transfer (Q16-16).
    var sourceFormat: FeedbackDocumentFormat? = nil
    var windowScope: FeedbackPreviewWindowScope? = nil
    var startLineOffset: Int? = nil
    var startLineUnknown: Bool? = nil
    static let maxBytes = 32 * 1024 * 1024
    static let ttl: TimeInterval = 3600
    static var directory: URL { SharedPreferenceStore.applicationSupportDirectory().appendingPathComponent("FeedbackTransfers", isDirectory: true) }

    /// Q32-07: Produce a transfer-safe display name strictly within the 255-byte UTF-8 decoder
    /// bound and free of path separators, preserving the document format extension on truncation.
    static func sanitizedDisplayName(_ rawName: String, format: FeedbackDocumentFormat? = nil) -> String {
        let stripped = rawName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackExt = format?.fileExtension ?? "md"
        let fallback = "document.\(fallbackExt)"
        guard !stripped.isEmpty else { return fallback }
        if stripped.utf8.count <= 255 {
            return stripped
        }
        let ns = stripped as NSString
        let rawExt = ns.pathExtension
        let ext = (!rawExt.isEmpty && rawExt.utf8.count <= 16) ? rawExt : fallbackExt
        let suffix = ".\(ext)"
        let maxStemBytes = 255 - suffix.utf8.count
        guard maxStemBytes >= 1 else { return fallback }
        let rawStem = ns.deletingPathExtension
        var truncated = ""
        var usedBytes = 0
        for scalar in rawStem.unicodeScalars {
            let scalarBytes = String(scalar).utf8.count
            if usedBytes + scalarBytes > maxStemBytes { break }
            truncated.unicodeScalars.append(scalar)
            usedBytes += scalarBytes
        }
        let stem = truncated.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = stem.isEmpty ? fallback : (stem + suffix)
        return result.utf8.count <= 255 ? result : fallback
    }

    static func decode(_ data: Data) -> Self? {
        guard data.count <= maxBytes, let value = try? JSONDecoder().decode(Self.self, from: data),
              value.document.utf8.count <= 20 * 1024 * 1024, (value.sample?.utf8.count ?? 0) <= 6000,
              value.displayName.utf8.count <= 255, !value.displayName.contains("/"), !value.displayName.contains("\\"),
              (value.startLineOffset.map { $0 >= 0 && $0 <= 100_000_000 } ?? true),
              value.request.review || value.request.materialReview == true,
              let metadata = try? JSONEncoder().encode(value.request), IncidentFeedbackRequest.decode(metadata) != nil else { return nil }
        return value
    }

    fileprivate static func withDirectoryLock<T>(in directory: URL, timeout: TimeInterval = 5.0, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let lockPath = directory.appendingPathComponent("transfer.lock").path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(fd) }
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
            let err = errno
            if err == EINTR { continue }
            if err != EWOULDBLOCK { throw CocoaError(.fileWriteNoPermission) }
            if Date() >= deadline {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            }
            usleep(15_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    fileprivate static func verifyPrivateRegularFile(_ file: URL) throws -> Date {
        var st = stat()
        let ok = file.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            return lstat(path, &st) == 0
        }
        guard ok,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              (st.st_mode & 0o777) == 0o600 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
    }

    /// Removes expired one-time transfer, handoff, and orphaned claimed files.
    static func sweepExpired(in directory: URL = Self.directory, now: Date = Date()) {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        _ = try? withDirectoryLock(in: directory) {
            sweepExpiredUnlocked(in: directory, now: now)
        }
    }

    fileprivate static func sweepExpiredUnlocked(in directory: URL, now: Date) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        ) else { return }
        for file in files where file.pathExtension == "json" {
            let name = file.deletingPathExtension().lastPathComponent
            let cutoff: Date?
            if UUID(uuidString: name) != nil {
                cutoff = now.addingTimeInterval(-ttl)
            } else if name.hasPrefix(IncidentFeedbackHandoff.prefix),
                      UUID(uuidString: String(name.dropFirst(IncidentFeedbackHandoff.prefix.count))) != nil {
                cutoff = now.addingTimeInterval(-IncidentFeedbackHandoff.ttl)
            } else if name.hasPrefix(PendingDirectFeedbackRegistration.prefix),
                      UUID(uuidString: String(name.dropFirst(PendingDirectFeedbackRegistration.prefix.count))) != nil {
                cutoff = now.addingTimeInterval(-PendingDirectFeedbackRegistration.ttl)
            } else if name.hasPrefix("claimed-") {
                cutoff = now.addingTimeInterval(-60)
            } else {
                cutoff = nil
            }
            guard let cutoff,
                  let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let mtime = values.contentModificationDate, mtime <= cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func remove(token: UUID, in directory: URL = Self.directory) {
        let file = directory.appendingPathComponent(token.uuidString + ".json")
        guard (try? verifyPrivateRegularFile(file)) != nil else { return }
        try? FileManager.default.removeItem(at: file)
    }

    func persist(in directory: URL = Self.directory, now: Date = Date()) throws -> UUID {
        let data = try JSONEncoder().encode(self)
        guard Self.decode(data) != nil else { throw CocoaError(.fileWriteOutOfSpace) }
        return try Self.withDirectoryLock(in: directory) {
            Self.sweepExpiredUnlocked(in: directory, now: now)
            let files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            )
            var retained = 0
            for file in files where file.pathExtension == "json" && UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                retained += 1
            }
            guard retained < 10 else { throw CocoaError(.fileWriteOutOfSpace) }
            let token = UUID()
            let file = directory.appendingPathComponent(token.uuidString + ".json")
            try PrivateFileWriter.writeAtomic(data, to: file)
            return token
        }
    }

    /// Optional test seam injecting `unlink` failure during single-use transfer claim (Q22-36).
    static var unlinkFileForTesting: ((String) -> Int32)?

    /// Opens a private regular file under the directory lock, validates owner/mode/TTL via `fstat`,
    /// unlinks the directory entry immediately while holding the open descriptor (failing closed if
    /// `unlink` does not succeed so tokens are strictly single-use; Q22-36), and returns the
    /// owned descriptor and stat so no concurrent sweep can delete a live claimed transfer.
    fileprivate static func openAndUnlinkPrivateFileLocked(
        _ file: URL,
        maxAge: TimeInterval,
        now: Date
    ) throws -> (fd: Int32, stat: stat) {
        let fd: Int32 = file.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              (st.st_mode & 0o777) == 0o600 else {
            Darwin.close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        // Require successful atomic removal under the directory lock BEFORE returning the claimed
        // descriptor so a failed unlink can never leave a reusable transfer token behind (Q22-36).
        let unlinkRC: Int32
        if let testUnlink = unlinkFileForTesting {
            unlinkRC = testUnlink(file.path)
        } else {
            unlinkRC = file.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { errno = EINVAL; return -1 }
                return Darwin.unlink(path)
            }
        }
        guard unlinkRC == 0 else {
            Darwin.close(fd)
            throw CocoaError(.fileWriteNoPermission)
        }
        let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
        guard mtime > now.addingTimeInterval(-maxAge) else {
            Darwin.close(fd)
            throw CocoaError(.fileReadNoPermission)
        }
        return (fd, st)
    }

    static func consume(token: UUID, in directory: URL = Self.directory, now: Date = Date()) throws -> Self {
        let (fd, st): (Int32, stat) = try withDirectoryLock(in: directory) {
            sweepExpiredUnlocked(in: directory, now: now)
            let file = directory.appendingPathComponent(token.uuidString + ".json")
            return try openAndUnlinkPrivateFileLocked(file, maxAge: ttl, now: now)
        }
        defer { Darwin.close(fd) }
        let raw = try BoundedFileReader.read(fromFileDescriptor: fd, stat: st, maxBytes: maxBytes)
        guard let value = decode(raw) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}

/// Short-lived, single-use authenticated handoff persisted by the XPC broker so only
/// authenticated broker launches can initiate direct non-review reports or bind a transfer token.
struct IncidentFeedbackHandoff: Codable {
    let request: IncidentFeedbackRequest
    let createdAt: Date
    static let prefix = "handoff-"
    static let ttl: TimeInterval = 300
    static let maxBytes = 24 * 1024

    static func hostURL(for token: UUID) -> URL {
        var components = URLComponents()
        components.scheme = "markdownpreview"
        components.host = "report-error"
        components.queryItems = [URLQueryItem(name: "handoff", value: token.uuidString)]
        return components.url!
    }

    static func remove(token: UUID, in directory: URL = IncidentDocumentTransfer.directory) {
        let file = directory.appendingPathComponent(prefix + token.uuidString + ".json")
        guard (try? IncidentDocumentTransfer.verifyPrivateRegularFile(file)) != nil else { return }
        try? FileManager.default.removeItem(at: file)
    }

    func persist(in directory: URL = IncidentDocumentTransfer.directory, now: Date = Date()) throws -> UUID {
        guard let reqData = try? JSONEncoder().encode(request),
              IncidentFeedbackRequest.decode(reqData) != nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maxBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        return try IncidentDocumentTransfer.withDirectoryLock(in: directory) {
            IncidentDocumentTransfer.sweepExpiredUnlocked(in: directory, now: now)
            let files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            )
            var retained = 0
            for file in files where file.pathExtension == "json" {
                let name = file.deletingPathExtension().lastPathComponent
                guard name.hasPrefix(Self.prefix),
                      UUID(uuidString: String(name.dropFirst(Self.prefix.count))) != nil else { continue }
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                retained += 1
            }
            guard retained < 20 else { throw CocoaError(.fileWriteOutOfSpace) }
            let token = UUID()
            let file = directory.appendingPathComponent(Self.prefix + token.uuidString + ".json")
            try PrivateFileWriter.writeAtomic(data, to: file)
            return token
        }
    }

    static func consume(token: UUID, in directory: URL = IncidentDocumentTransfer.directory, now: Date = Date()) throws -> IncidentFeedbackRequest {
        let (fd, st): (Int32, stat) = try IncidentDocumentTransfer.withDirectoryLock(in: directory) {
            IncidentDocumentTransfer.sweepExpiredUnlocked(in: directory, now: now)
            let file = directory.appendingPathComponent(prefix + token.uuidString + ".json")
            return try IncidentDocumentTransfer.openAndUnlinkPrivateFileLocked(file, maxAge: ttl, now: now)
        }
        defer { Darwin.close(fd) }
        let raw = try BoundedFileReader.read(fromFileDescriptor: fd, stat: st, maxBytes: maxBytes)
        guard let handoff = try? JSONDecoder().decode(Self.self, from: raw),
              handoff.createdAt > now.addingTimeInterval(-ttl),
              handoff.createdAt <= now.addingTimeInterval(60),
              let reqData = try? JSONEncoder().encode(handoff.request),
              let validated = IncidentFeedbackRequest.decode(reqData) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return validated
    }
}

/// ID-only pending My Feedback discovery marker persisted by the authenticated broker ONLY after a
/// direct Quick Look GitHub issue form actually opened, carrying zero notes or document bytes (Q16-11).
struct PendingDirectFeedbackRegistration: Codable, Equatable {
    let incidentID: UUID
    let date: Date
    let createdAt: Date
    static let prefix = "direct-reg-"
    static let ttl: TimeInterval = 7 * 86400
    static let maxBytes = 2048
    static let maxRetained = 50

    static func decode(_ data: Data) -> Self? {
        guard data.count <= Self.maxBytes,
              let decoded = try? JSONDecoder().decode(Self.self, from: data) else {
            return nil
        }
        let validDates = (-62135596800.0...253402300799.0)
        guard decoded.date.timeIntervalSince1970.isFinite,
              validDates.contains(decoded.date.timeIntervalSince1970),
              decoded.createdAt.timeIntervalSince1970.isFinite,
              validDates.contains(decoded.createdAt.timeIntervalSince1970) else {
            return nil
        }
        return decoded
    }

    @discardableResult
    func persist(in directory: URL = IncidentDocumentTransfer.directory, now: Date = Date()) throws -> UUID {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maxBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        return try IncidentDocumentTransfer.withDirectoryLock(in: directory) {
            IncidentDocumentTransfer.sweepExpiredUnlocked(in: directory, now: now)
            let targetFilename = Self.prefix + incidentID.uuidString + ".json"
            let files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            )
            var retained = 0
            var alreadyPresentForIncident = false
            for file in files where file.pathExtension == "json" {
                let name = file.deletingPathExtension().lastPathComponent
                guard name.hasPrefix(Self.prefix),
                      UUID(uuidString: String(name.dropFirst(Self.prefix.count))) != nil else { continue }
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                if file.lastPathComponent == targetFilename {
                    alreadyPresentForIncident = true
                }
                retained += 1
            }
            // Replacing an already-present valid registration for the SAME incident does not increase
            // directory occupancy, so retries after broker restart succeed even when 50 files exist (Q25-12).
            guard alreadyPresentForIncident || retained < Self.maxRetained else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            let file = directory.appendingPathComponent(targetFilename)
            try PrivateFileWriter.writeAtomic(data, to: file)
            return incidentID
        }
    }

    struct PeekBatch {
        let records: [PendingDirectFeedbackRegistration]
        let hadTransientFailure: Bool
    }

    /// Test seam to inject transient read errors after opening a registration marker (H18-10).
    static var readFileDataForTesting: ((Int32, stat) throws -> Data)?

    /// Errno-preserving directory probe distinguishing confirmed `ENOENT` absence from transient
    /// permission/I/O failures (`EACCES`, `EIO`, `ENOTDIR`) so Stop Tracking suppression is never
    /// reversed on a temporary directory access error (R41 F-04).
    private enum DirectoryProbe {
        case present
        case absent
        case transientError(Int32)
    }

    private static func probeDirectory(_ directory: URL) -> DirectoryProbe {
        var st = stat()
        let rc = directory.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { errno = EINVAL; return -1 }
            return Darwin.lstat(p, &st)
        }
        if rc == 0 {
            return (st.st_mode & S_IFMT) == S_IFDIR ? .present : .transientError(ENOTDIR)
        }
        let err = errno
        if err == ENOENT { return .absent }
        return .transientError(err)
    }

    /// Reads valid unexpired registration markers WITHOUT unlinking them first so transient I/O
    /// errors or interrupted host history saves never lose the only tracking marker (H18-10).
    /// Permanently expired or corrupt markers are cleaned up under the lock; valid markers remain
    /// on disk until `acknowledge(_:in:)` is called after durable merge (or explicit opt-out).
    static func peekAll(in directory: URL = IncidentDocumentTransfer.directory, now: Date = Date()) -> PeekBatch {
        switch probeDirectory(directory) {
        case .absent:
            return PeekBatch(records: [], hadTransientFailure: false)
        case .transientError:
            return PeekBatch(records: [], hadTransientFailure: true)
        case .present:
            break
        }
        var opened: [(file: URL, expectedID: UUID, fd: Int32, stat: stat)] = []
        var hadTransient = false
        let lockResult: Void? = try? IncidentDocumentTransfer.withDirectoryLock(in: directory) {
            IncidentDocumentTransfer.sweepExpiredUnlocked(in: directory, now: now)
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            ) else {
                hadTransient = true
                return
            }
            for file in files where file.pathExtension == "json" {
                let name = file.deletingPathExtension().lastPathComponent
                guard name.hasPrefix(Self.prefix),
                      let expectedID = UUID(uuidString: String(name.dropFirst(Self.prefix.count))) else { continue }
                let fd: Int32 = file.withUnsafeFileSystemRepresentation { path -> Int32 in
                    guard let path else { errno = EINVAL; return -1 }
                    return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                }
                guard fd >= 0 else {
                    if errno != ENOENT && errno != ELOOP { hadTransient = true }
                    continue
                }
                var st = stat()
                guard Darwin.fstat(fd, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG,
                      st.st_uid == getuid(),
                      (st.st_mode & 0o777) == 0o600 else {
                    Darwin.close(fd)
                    continue
                }
                let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
                guard mtime > now.addingTimeInterval(-Self.ttl) else {
                    Darwin.close(fd)
                    _ = file.withUnsafeFileSystemRepresentation { p in p.map { Darwin.unlink($0) } ?? -1 }
                    continue
                }
                opened.append((file, expectedID, fd, st))
            }
        }
        if lockResult == nil {
            return PeekBatch(records: [], hadTransientFailure: true)
        }

        var records: [Self] = []
        var seen = Set<UUID>()
        var corruptFiles: [(file: URL, stat: stat)] = []
        let reader = Self.readFileDataForTesting
        for (file, expectedID, fd, st) in opened {
            defer { Darwin.close(fd) }
            let raw: Data
            do {
                if let reader {
                    raw = try reader(fd, st)
                } else {
                    raw = try BoundedFileReader.read(fromFileDescriptor: fd, stat: st, maxBytes: Self.maxBytes)
                }
            } catch let cocoa as CocoaError where cocoa.code == .fileReadTooLarge {
                // Confirmed over-limit registration files can never decode validly; clean them up
                // under the identity-verified lock so they do not occupy capacity or stick transient
                // failure retries forever (Q21-10).
                corruptFiles.append((file, st))
                continue
            } catch {
                // Retain the marker on disk so a transient I/O error retries on the next drain (H18-10).
                hadTransient = true
                continue
            }
            // R41 F-16: Validate through `Self.decode` AND require `record.incidentID == expectedID`
            // so a renamed marker (`direct-reg-A.json` containing payload B) can never be repeatedly
            // consumed under B while leaving A behind on disk.
            guard let record = Self.decode(raw),
                  record.incidentID == expectedID,
                  record.createdAt > now.addingTimeInterval(-Self.ttl),
                  record.createdAt <= now.addingTimeInterval(60) else {
                corruptFiles.append((file, st))
                continue
            }
            if seen.insert(record.incidentID).inserted {
                records.append(record)
            }
        }
        if !corruptFiles.isEmpty {
            _ = try? IncidentDocumentTransfer.withDirectoryLock(in: directory) {
                for (file, oldStat) in corruptFiles {
                    // Verify the path still refers to the exact same opened private regular file
                    // (dev/ino/size/mtime) before unlinking so a valid replacement persisted while
                    // decoding is never deleted (Q20-14).
                    var curStat = stat()
                    let statOK = file.withUnsafeFileSystemRepresentation { p -> Bool in
                        guard let p else { return false }
                        return Darwin.lstat(p, &curStat) == 0
                    }
                    guard statOK,
                          (curStat.st_mode & S_IFMT) == S_IFREG,
                          curStat.st_uid == getuid(),
                          (curStat.st_mode & 0o777) == 0o600,
                          curStat.st_dev == oldStat.st_dev,
                          curStat.st_ino == oldStat.st_ino,
                          curStat.st_size == oldStat.st_size,
                          curStat.st_mtimespec.tv_sec == oldStat.st_mtimespec.tv_sec,
                          curStat.st_mtimespec.tv_nsec == oldStat.st_mtimespec.tv_nsec else {
                        continue
                    }
                    _ = file.withUnsafeFileSystemRepresentation { p in p.map { Darwin.unlink($0) } ?? -1 }
                }
            }
        }
        return PeekBatch(records: records, hadTransientFailure: hadTransient)
    }

    /// Removes acknowledged direct-registration marker files under the shared directory lock and
    /// returns the subset of `incidentIDs` confirmed absent on disk so callers never clear
    /// Stop Tracking suppression when unlink fails (e.g. Finder-locked marker) (H18-10, H30-07).
    @discardableResult
    static func acknowledge(_ incidentIDs: Set<UUID>, in directory: URL = IncidentDocumentTransfer.directory) -> Set<UUID> {
        guard !incidentIDs.isEmpty else { return [] }
        switch probeDirectory(directory) {
        case .absent:
            return incidentIDs
        case .transientError:
            // R41 F-04: Never confirm absence on EACCES/EIO/ENOTDIR so Stop Tracking stays intact.
            return []
        case .present:
            break
        }
        var confirmedAbsent = Set<UUID>()
        _ = try? IncidentDocumentTransfer.withDirectoryLock(in: directory) {
            for id in incidentIDs {
                let file = directory.appendingPathComponent(Self.prefix + id.uuidString + ".json")
                if (try? IncidentDocumentTransfer.verifyPrivateRegularFile(file)) != nil {
                    let unlinked = file.withUnsafeFileSystemRepresentation { p -> Bool in
                        guard let p else { return false }
                        if Darwin.unlink(p) == 0 { return true }
                        return errno == ENOENT
                    }
                    if unlinked {
                        confirmedAbsent.insert(id)
                    }
                } else {
                    var st = stat()
                    let missing = file.withUnsafeFileSystemRepresentation { p -> Bool in
                        guard let p else { return false }
                        return Darwin.lstat(p, &st) != 0 && errno == ENOENT
                    }
                    if missing {
                        confirmedAbsent.insert(id)
                    }
                }
            }
        }
        return confirmedAbsent
    }

    /// Reads valid unexpired direct-registration markers and acknowledges ONLY those successfully
    /// decoded, preserving any marker whose read hit a transient I/O error (H18-10).
    static func consumeAll(in directory: URL = IncidentDocumentTransfer.directory, now: Date = Date()) -> [Self] {
        let batch = peekAll(in: directory, now: now)
        if !batch.records.isEmpty {
            acknowledge(Set(batch.records.map(\.incidentID)), in: directory)
        }
        return batch.records
    }
}
