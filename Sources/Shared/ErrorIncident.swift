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
    static let domains: Set<String> = [
        "SUSparkleErrorDomain", NSCocoaErrorDomain, NSPOSIXErrorDomain,
        NSURLErrorDomain, NSOSStatusErrorDomain, "WKErrorDomain",
        "com.xykong.Markdown.ExternalEditor", "other"
    ]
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
        !ErrorIncident.cleanSettings([key: after]).isEmpty
            && (["missing", "invalid"].contains(before) || !ErrorIncident.cleanSettings([key: before]).isEmpty)
            && (-62135596800...253402300799).contains(date.timeIntervalSince1970)
    }
}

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
            (-62135596800...253402300799).contains($0.date.timeIntervalSince1970)
                && $0.elapsed.isFinite && (0...604800).contains($0.elapsed)
        } && Swift.zip(events, events.dropFirst()).allSatisfy { $0.elapsed <= $1.elapsed }
    }
    var report: [String] {
        ["", "## Update session", "Session: \(id.uuidString)",
         "Failure category: \(failure?.rawValue ?? "unclassified")", "Events truncated: \(truncated)"] + events.map {
            "- \(ISO8601DateFormatter().string(from: $0.date)) (+\(String(format: "%.3f", $0.elapsed))s): \($0.stage.rawValue)"
        }
    }
}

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
            case "extensionVersion", "lastExplicitPreviewTestVersion", "lastVerifiedPreviewTestVersion":
                return value == "unknown" || ErrorIncident.cleanEnvironment(["appVersion": value])["appVersion"] != nil
            case "lastExplicitPreviewTest": return ErrorIncident.allowedProbeOutcomes.contains(value)
            case "lastVerifiedPreviewTest": return QuickLookDiagnosticAllowlist.verifiedProbeOutcomes.contains(value)
            case "lastExplicitPreviewTestAt", "lastVerifiedPreviewTestAt":
                return value.utf8.count <= 40 && ISO8601DateFormatter().date(from: value) != nil
            case "actualFinderProvider": return value == "unknown-registration-is-not-runtime-proof"
            default: return false
            }
        }
    }
    var isValid: Bool {
        fields == Self.sanitize(fields) && (-62135596800...253402300799).contains(date.timeIntervalSince1970)
    }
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
        if isBeyondAppLimit { return .revealInFinder }
        return .openInApp
    }

    static func failureKind(fileSize: UInt64) -> FailureKind {
        fileSize > UInt64(BoundedFileReader.documentLimit) ? .previewLimitBeyondApp : .previewLimit
    }
}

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

enum FeedbackPreviewWindowScope: String, Codable, Equatable {
    case full
    case head
    case tail
    case unknown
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

    enum Stage {
        static let reportSave = "report-save"
        static let archiveSave = "archive-save"
        static let reportSaveRestored = "report-save-restored"
        static let archiveSaveRestored = "archive-save-restored"
        static let failedSaveSpillCleanup = "failed-save-spill-cleanup"
    }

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

    init(
        kind: FailureKind,
        source: IncidentSource,
        phase: IncidentPhase = .failed,
        scope: UUID? = nil,
        error: Error? = nil,
        environment: [String: String] = [:],
        settings: [String: String] = [:],
        stage: String? = nil
    ) {
        schema = 1
        id = UUID()
        self.scope = scope ?? id
        date = Date()
        self.kind = kind
        self.source = source
        self.phase = phase
        self.environment = Self.cleanEnvironment(environment)
        self.settings = Self.cleanSettings(settings)
        self.stage = stage.flatMap { Self.allowedStages.contains($0) ? $0 : nil }
        var chain: [IncidentCode] = []
        var current = error as NSError?
        while let item = current, chain.count < 8 {
            chain.append(IncidentCode(
                domain: IncidentCode.domains.contains(item.domain) ? item.domain : "other",
                code: item.code
            ))
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        codes = chain
        steps = []
        settingChanges = []
        previewTest = nil
    }

    private init(
        copying other: ErrorIncident,
        id: UUID,
        scope: UUID,
        source: IncidentSource? = nil,
        environment: [String: String]? = nil,
        stage: String? = nil,
        reason: IncidentReason? = nil
    ) {
        self.schema = other.schema
        self.id = id
        self.scope = scope
        self.date = other.date
        self.kind = other.kind
        self.source = source ?? other.source
        self.phase = other.phase
        self.codes = other.codes
        self.environment = environment ?? other.environment
        self.settings = other.settings
        self.steps = other.steps
        self.settingChanges = other.settingChanges
        self.previewTest = other.previewTest
        self.historyUnavailable = other.historyUnavailable
        self.reason = reason ?? other.reason
        self.recoveryAction = other.recoveryAction
        self.renderingBlocker = other.renderingBlocker
        self.stage = stage ?? other.stage
        self.quickLookCheck = other.quickLookCheck
        self.updateSession = other.updateSession
    }

    func withFreshIdentity() -> ErrorIncident {
        let fresh = UUID()
        return ErrorIncident(copying: self, id: fresh, scope: fresh)
    }

    func withCLIContext(
        environment: [String: String],
        stage fallbackStage: String,
        reason fallbackReason: IncidentReason
    ) -> ErrorIncident {
        let cleanedEnv = Self.cleanEnvironment(environment)
        let resolvedStage = self.stage ?? (Self.allowedStages.contains(fallbackStage) ? fallbackStage : nil)
        return ErrorIncident(
            copying: self,
            id: id,
            scope: scope,
            source: .cli,
            environment: cleanedEnv,
            stage: resolvedStage,
            reason: self.reason ?? fallbackReason
        )
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.utf8.count <= 128 && value.range(of: pattern, options: .regularExpression) != nil
    }

    static func cleanEnvironment(_ values: [String: String]) -> [String: String] {
        values.filter { key, value in
            if value == "unknown" {
                return ["appVersion", "targetVersion", "appBuild", "macOS", "macOSBuild", "architecture", "languagePreference"].contains(key)
            }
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
            case "enableMermaid", "enableKatex", "enableEmoji", "enableTypst", "showLineNumbers", "showCopyButtons", "collapseBlockquotesByDefault":
                return ["true", "false"].contains(value)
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
        if kind == .relaunch && stage == "preference-save" { return "Preference could not be saved" }
        if kind == .renderer && stage == "follow-status" { return "Live updates stopped" }
        if kind == .usageSettings && stage == "usage-read" { return "Usage statistics status could not be read" }
        if phase == .timeout {
            if kind == .fileRead && stage == "open-document" { return "Opening document was not confirmed" }
            if kind == .search && stage == "search-open" { return "Opening search was not confirmed" }
            if kind == .browser && stage == "github-open" { return "Opening GitHub was not confirmed" }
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
        if kind == .usageSettings && (stage == "usage-enable" || stage == "usage-disable") {
            return "FluxMarkdown could not save your usage statistics preference. Try turning usage statistics \(stage == "usage-enable" ? "on" : "off") again."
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
        (renderingBlocker == nil || ([.math, .diagram, .mermaid, .typst, .graphviz, .vega, .images, .renderer].contains(renderingBlocker!) && [.exportHTML, .exportPDF].contains(kind)))
            && (stage == nil || Self.allowedStages.contains(stage!))
            && schema == 1 && (-62135596800...253402300799).contains(date.timeIntervalSince1970)
            && codes.count <= 8 && steps.count <= 12
            && (quickLookCheck?.isValid ?? true) && (updateSession?.isValid ?? true)
            && settingChanges.count <= 5 && settingChanges.allSatisfy(\.isValid)
            && (previewTest == nil || Self.allowedProbeOutcomes.contains(previewTest!))
            && codes.allSatisfy { IncidentCode.domains.contains($0.domain) }
            && steps.allSatisfy { (-62135596800...253402300799).contains($0.date.timeIntervalSince1970) }
            && environment == Self.cleanEnvironment(environment)
            && settings == Self.cleanSettings(settings)
    }

    func encoded() throws -> Data { try JSONEncoder().encode(self) }

    static func decode(_ data: Data) -> ErrorIncident? {
        guard data.count <= 16384, let value = try? JSONDecoder().decode(Self.self, from: data), value.isValid else { return nil }
        return value
    }

    var report: String {
        let formatter = ISO8601DateFormatter()
        var lines = [
            "# FluxMarkdown error report",
            "Incident: \(id.uuidString)",
            "Time: \(formatter.string(from: date))",
            "Source: \(source.rawValue)",
            "Operation: \(kind.rawValue)",
            "Phase: \(phase.rawValue)",
            "Error chain: " + codes.map { "\($0.domain):\($0.code)" }.joined(separator: " → ")
        ]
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
            guard value.hasPrefix("FM-"), value.utf8.count == 67,
                  value.dropFirst(3).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            return "\n\nAttachment reference: \(value) (private; maintainers only)\n"
        } ?? ""
        let attachmentText = !privateText.isEmpty ? privateText : attachment.map { "\n\n[Download reproduction ZIP](\($0.absoluteString))\n" } ?? ""
        let fixedHeader = kind == .general
            ? "Incident: \(id.uuidString)\n"
            : "Operation: \(kind.rawValue)\nObserved result: \(displayTitle)\nIncident: \(id.uuidString)\n"
        var userNotes = String(notes.prefix(600))
        var omissionNotice = ""
        var diagnostic = includeDiagnostics ? (customDiagnostics ?? report) : ""
        let issueTitle = kind == .general ? displayTitle : "[\(kind.rawValue)] \(displayTitle)"

        func buildURL(omission: String, notesValue: String, diagValue: String) -> URL {
            var c = URLComponents(string: "https://github.com/xykong/flux-markdown/issues/new")!
            let description = omission + fixedHeader + notesValue
            var items = [URLQueryItem(name: "title", value: issueTitle)]
            if useTemplate {
                items.append(URLQueryItem(name: "template", value: "app_error.yml"))
                items.append(URLQueryItem(name: "description", value: attachmentText + description))
                if !diagValue.isEmpty { items.append(URLQueryItem(name: "diagnostics", value: diagValue)) }
            } else {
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
        if url.absoluteString.utf8.count > maxBytes && !diagnostic.isEmpty {
            truncated = true
            let emptyDiagURL = buildURL(omission: omissionNotice, notesValue: userNotes, diagValue: "")
            if emptyDiagURL.absoluteString.utf8.count > maxBytes {
                diagnostic = ""
                url = emptyDiagURL
            } else {
                let diagLines = diagnostic.split(separator: "\n", omittingEmptySubsequences: false)
                var lo = 0, hi = diagLines.count - 1, bestURL = emptyDiagURL, bestCount = 0
                while lo <= hi {
                    let mid = (lo + hi) / 2
                    let candidate = mid == 0 ? "" : diagLines.prefix(mid).joined(separator: "\n")
                    let candidateURL = buildURL(omission: omissionNotice, notesValue: userNotes, diagValue: candidate)
                    if candidateURL.absoluteString.utf8.count <= maxBytes {
                        bestCount = mid; bestURL = candidateURL; lo = mid + 1
                    } else { hi = mid - 1 }
                }
                diagnostic = bestCount == 0 ? "" : diagLines.prefix(bestCount).joined(separator: "\n")
                url = bestURL
            }
        }
        if url.absoluteString.utf8.count > maxBytes && !userNotes.isEmpty {
            truncated = true
            let chars = Array(userNotes)
            var lo = 0, hi = chars.count - 1, bestURL = buildURL(omission: omissionNotice, notesValue: "", diagValue: diagnostic), bestCount = 0
            while lo <= hi {
                let mid = (lo + hi) / 2
                let candidateURL = buildURL(omission: omissionNotice, notesValue: String(chars.prefix(mid)), diagValue: diagnostic)
                if candidateURL.absoluteString.utf8.count <= maxBytes {
                    bestCount = mid; bestURL = candidateURL; lo = mid + 1
                } else { hi = mid - 1 }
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
}
