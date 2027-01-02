import Foundation
import CoreServices
import AppKit

struct RegistrationCommandResult {
    let status: Int32
    let output: String
    let outputTruncated: Bool
    let readError: Bool

    init(status: Int32, output: String, outputTruncated: Bool = false, readError: Bool = false) {
        self.status = status
        self.output = output
        self.outputTruncated = outputTruncated
        self.readError = readError
    }

    var isOutputComplete: Bool {
        !outputTruncated && !readError
    }
}

/// Strictly parses mutually exclusive CLI operating modes before any side effects occur,
/// supporting `--` to terminate options so filenames matching flags cannot trigger repair modes.
enum CLIArgumentMode: Equatable {
    case gui
    case registerOnly
    case defaultMDState
    case defaultMDRoles
    case reconcileEditorState(baselinePath: String)
    case repairQuickLook(editorStateJSON: String?)
    case quickLookDiagnostics
    case quickLookSelfTest(probeToken: UUID)
    case exportPDF(inputPath: String, outputPath: String?)
    case invalid(message: String, mode: String? = nil)
}

enum CLIArgumentRouter {
    private static let knownModes: Set<String> = [
        "--default-md-state",
        "--default-md-roles",
        "--reconcile-editor-state",
        "--repair-quicklook",
        "--quicklook-diagnostics",
        "--quicklook-self-test",
        "--export-pdf",
        "--register-only",
    ]

    private static let valueTakingLaunchFlags: Set<String> = [
        "-AppleLanguages",
        "-NSDocumentRevisionsDebugMode",
        "-NSConstraintBasedLayoutVisualizeMutuallyExclusiveConstraints",
    ]

    /// Strips any inline `=...` operand from an unknown CLI long option and validates the remaining
    /// option name so stderr never echoes private paths or inline JSON operands (H33-14).
    static func sanitizedUnknownOptionDisplayName(_ rawOption: String) -> String {
        let nameOnly: String
        if let eqIdx = rawOption.firstIndex(of: "=") {
            nameOnly = String(rawOption[..<eqIdx])
        } else {
            nameOnly = rawOption
        }
        guard nameOnly.hasPrefix("--"), nameOnly.count > 2, nameOnly.count <= 40 else {
            return "--<invalid>"
        }
        let suffix = nameOnly.dropFirst(2)
        let allowed = suffix.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar == "-" || scalar == "_"
        }
        return allowed ? nameOnly : "--<invalid>"
    }

    static func parse(_ arguments: [String]) -> CLIArgumentMode {
        let rawArgs = Array(arguments.dropFirst())
        if rawArgs.isEmpty { return .gui }

        // Strip standard macOS LaunchServices/AppKit launch arguments ONLY from the leading prefix
        // before any mode flag, `--` terminator, or positional operand so filenames like `-psn_final.pdf`
        // after `--` are passed through verbatim.
        var i = 0
        while i < rawArgs.count {
            let arg = rawArgs[i]
            if arg.hasPrefix("-psn_") {
                i += 1
                continue
            }
            if valueTakingLaunchFlags.contains(arg) {
                guard i + 1 < rawArgs.count else {
                    return .invalid(message: "Missing value for launch option \(arg)")
                }
                let next = rawArgs[i + 1]
                if next == "--"
                    || knownModes.contains(next)
                    || valueTakingLaunchFlags.contains(next)
                    || next.hasPrefix("--")
                    || next.hasPrefix("-psn_") {
                    return .invalid(message: "Missing value for launch option \(arg)")
                }
                i += 2
                continue
            }
            break
        }
        let filtered = Array(rawArgs[i...])

        guard let first = filtered.first else { return .gui }
        if first == "--register-only" {
            return filtered.count == 1 ? .registerOnly : .invalid(message: "Unexpected arguments after --register-only", mode: first)
        }

        // If the first argument is NOT one of our CLI mode flags:
        // - explicit `--` allows GUI file arguments starting with `-`
        // - supported flags supplied with an inline `=...` operand return a fixed usage message
        //   without echoing the operand path or JSON (H33-14)
        // - any other leading `--...` long option echoes ONLY a bounded, validated option name
        //   with any attached `=...` value stripped.
        guard knownModes.contains(first) else {
            if first == "--" {
                return .gui
            }
            if first == "--editor-state" || first == "--probe-token" {
                return .invalid(message: "Option \(first) requires a mode flag")
            }
            if first.hasPrefix("--") {
                if let eqIdx = first.firstIndex(of: "=") {
                    let flagName = String(first[..<eqIdx])
                    switch flagName {
                    case "--export-pdf":
                        return .invalid(message: "Usage: FluxMarkdown --export-pdf [--] <input.md> [output.pdf]", mode: "--export-pdf")
                    case "--repair-quicklook":
                        return .invalid(message: "Usage: FluxMarkdown --repair-quicklook [--editor-state <json>]", mode: "--repair-quicklook")
                    case "--reconcile-editor-state":
                        return .invalid(message: "Usage: FluxMarkdown --reconcile-editor-state <path>", mode: "--reconcile-editor-state")
                    case "--quicklook-self-test":
                        return .invalid(message: "Usage: FluxMarkdown --quicklook-self-test [--probe-token <uuid>]", mode: "--quicklook-self-test")
                    case "--default-md-state", "--default-md-roles", "--quicklook-diagnostics", "--register-only":
                        return .invalid(message: "Unexpected arguments for \(flagName)", mode: flagName)
                    case "--editor-state", "--probe-token":
                        return .invalid(message: "Option \(flagName) requires a mode flag")
                    default:
                        let safeFlag = Self.sanitizedUnknownOptionDisplayName(flagName)
                        return .invalid(message: "Unknown option: \(safeFlag)")
                    }
                }
                let safeFlag = Self.sanitizedUnknownOptionDisplayName(first)
                return .invalid(message: "Unknown option: \(safeFlag)")
            }
            return .gui
        }

        let rest = Array(filtered.dropFirst())
        switch first {
        case "--default-md-state":
            guard rest.isEmpty else { return .invalid(message: "Unexpected arguments for --default-md-state", mode: first) }
            return .defaultMDState
        case "--default-md-roles":
            guard rest.isEmpty else { return .invalid(message: "Unexpected arguments for --default-md-roles", mode: first) }
            return .defaultMDRoles
        case "--reconcile-editor-state":
            var positional = rest
            let hadTerminator = positional.first == "--"
            if hadTerminator { positional.removeFirst() }
            guard positional.count == 1, !positional[0].isEmpty else {
                return .invalid(message: "Usage: FluxMarkdown --reconcile-editor-state <path>", mode: "--reconcile-editor-state")
            }
            if !hadTerminator && positional[0].hasPrefix("--") {
                return .invalid(
                    message: "Unexpected option after --reconcile-editor-state; use `--` or `./--name` before filenames starting with `--`.",
                    mode: "--reconcile-editor-state"
                )
            }
            return .reconcileEditorState(baselinePath: positional[0])
        case "--quicklook-diagnostics":
            guard rest.isEmpty else { return .invalid(message: "Unexpected arguments for --quicklook-diagnostics", mode: first) }
            return .quickLookDiagnostics
        case "--repair-quicklook":
            if rest.isEmpty { return .repairQuickLook(editorStateJSON: nil) }
            if rest.count == 2 && rest[0] == "--editor-state" {
                return .repairQuickLook(editorStateJSON: rest[1])
            }
            return .invalid(message: "Usage: FluxMarkdown --repair-quicklook [--editor-state <json>]", mode: first)
        case "--quicklook-self-test":
            if rest.isEmpty { return .quickLookSelfTest(probeToken: UUID()) }
            if rest.count == 2 && rest[0] == "--probe-token" {
                guard let token = UUID(uuidString: rest[1]) else {
                    return .invalid(message: "Invalid --probe-token; use a UUID or omit the option.", mode: first)
                }
                return .quickLookSelfTest(probeToken: token)
            }
            return .invalid(message: "Usage: FluxMarkdown --quicklook-self-test [--probe-token <uuid>]", mode: first)
        case "--export-pdf":
            var positional = rest
            let hadTerminator = positional.first == "--"
            if hadTerminator { positional.removeFirst() }
            guard positional.count == 1 || positional.count == 2 else {
                return .invalid(message: "Usage: FluxMarkdown --export-pdf [--] <input.md> [output.pdf]", mode: "--export-pdf")
            }
            // Reject reserved options and any unescaped `--...` long options unless separated by `--` (H5-19).
            if !hadTerminator && positional.contains(where: { $0.hasPrefix("--") }) {
                return .invalid(message: "Unexpected option after --export-pdf; use `--` before filenames starting with `--`.", mode: "--export-pdf")
            }
            guard !positional[0].isEmpty else {
                return .invalid(message: "Input path must not be empty", mode: "--export-pdf")
            }
            let outPath = positional.count == 2 ? positional[1] : nil
            if let outPath, outPath.isEmpty {
                return .invalid(message: "Output path must not be empty", mode: "--export-pdf")
            }
            return .exportPDF(inputPath: positional[0], outputPath: outPath)
        default:
            return .gui
        }
    }
}

/// Shared classifier for `codesign --verify` exit status across both repair and diagnostics (H18).
enum QuickLookSignatureStatus: String, Equatable {
    case valid = "valid"
    case timeout = "timeout"
    case launchFailed = "launch-failed"
    case invalid = "invalid"

    static func classify(status: Int32) -> Self {
        switch status {
        case 0: return .valid
        case -15: return .timeout
        case -1: return .launchFailed
        default: return .invalid
        }
    }

    var isInconclusive: Bool {
        self == .timeout || self == .launchFailed
    }
}

struct QuickLookRepairResult {
    enum EditorVerificationStatus: String, Equatable {
        case notChecked = "not-checked"
        case preserved = "preserved"
        case noPriorEditor = "no-prior-editor"
        case thirdPartyChanged = "third-party-changed"
        case unconfirmed = "unconfirmed"
    }

    var errors: [String] = []
    var warnings: [String] = []
    var editorVerificationStatus: EditorVerificationStatus = .notChecked
    var priorPluginElection: String? = nil
    var pluginElectionRollbackState: String = "unknown"
    var succeeded: Bool { errors.isEmpty }

    var allWarningStages: [String] {
        var stages: [String] = []
        if warnings.contains(where: { $0.hasPrefix("cache-reset:") }) { stages.append("qlmanage-reset") }
        if warnings.contains("editor-preservation-unconfirmed") { stages.append("editor-preservation-unconfirmed") }
        if warnings.contains("launchservices-spotlight-scan") { stages.append("launchservices-spotlight-scan") }
        if stages.isEmpty && !warnings.isEmpty { stages.append("repair-warning") }
        return stages
    }

    var warningStage: String? {
        let stages = allWarningStages
        guard !stages.isEmpty else { return nil }
        if stages.count == 1 { return stages[0] }
        // Encode all distinct safe warning stages into a bounded allowlisted stage token so
        // simultaneous LaunchServices + cache/editor warnings are never dropped (H9-43).
        let compact = stages.map { stage -> String in
            switch stage {
            case "qlmanage-reset": return "cache"
            case "editor-preservation-unconfirmed": return "editor"
            case "launchservices-spotlight-scan": return "spotlight"
            default: return stage
            }
        }.joined(separator: "-")
        return "repair-warn-\(compact)"
    }

    var primaryWarningErrorCode: Error? {
        guard let cacheWarning = warnings.first(where: { $0.hasPrefix("cache-reset:") }) else { return nil }
        let parsed = Self.parsedError(cacheWarning)
        guard let code = parsed.code else { return nil }
        if code == -15 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)) }
        if code == -1 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
        return NSError(domain: "other", code: code)
    }

    private static func parsedError(_ entry: String) -> (step: String, code: Int?) {
        let parts = entry.split(separator: ":", maxSplits: 1)
        if parts.count == 2 {
            return (String(parts[0]), Int(parts[1]))
        }
        return (entry, nil)
    }

    var isSignatureInconclusive: Bool {
        errors.contains { entry in
            let parsed = Self.parsedError(entry)
            guard parsed.step == "signature", let code = parsed.code else { return false }
            return QuickLookSignatureStatus.classify(status: Int32(code)).isInconclusive
        }
    }

    var isBundleInvalid: Bool {
        errors.contains { entry in
            if entry == "invalid-app-or-editor-state" { return true }
            let parsed = Self.parsedError(entry)
            if parsed.step == "signature" {
                guard let code = parsed.code else { return true }
                return QuickLookSignatureStatus.classify(status: Int32(code)) == .invalid
            }
            return false
        }
    }

    /// Single prioritized error entry shared by `failureStage` and `primaryErrorCode` so heading,
    /// incident stage, and error code always agree on the same structured failure (H7-04).
    private var primaryErrorEntry: String? {
        if let lockBusy = errors.first(where: { $0 == "repair-ledger-lock-busy" }) {
            return lockBusy
        }
        if let lockFailed = errors.first(where: { $0 == "repair-ledger-lock-failed" }) {
            return lockFailed
        }
        if let startupUnresolved = errors.first(where: { $0 == "repair-startup-recovery-unresolved" || $0 == "repair-startup-recovery-divergent-election" }) {
            return startupUnresolved
        }
        if let baselineUnrepresentable = errors.first(where: { $0 == "repair-baseline-unrepresentable" }) {
            return baselineUnrepresentable
        }
        if let baselineLedger = errors.first(where: { $0 == "repair-baseline-ledger-failed" }) {
            return baselineLedger
        }
        if let commitLedger = errors.first(where: { $0 == "repair-commit-ledger-failed" }) {
            return commitLedger
        }
        if let electionRollback = errors.first(where: { $0 == "extension-election-rollback-failed" }) {
            return electionRollback
        }
        if let electionLedgerRetire = errors.first(where: { $0 == "extension-election-ledger-retire-failed" }) {
            return electionLedgerRetire
        }
        if let rollback = errors.first(where: { Self.parsedError($0).step == "preview-order-rollback" }) {
            return rollback
        }
        if let readback = errors.first(where: { $0 == "preview-order-readback-failed" }) {
            return readback
        }
        if let unconfirmed = errors.first(where: { $0 == "preview-order-unconfirmed" }) {
            return unconfirmed
        }
        if let ledger = errors.first(where: { $0 == "preview-order-ledger-failed" }) {
            return ledger
        }
        return errors.first
    }

    var relatedErrorSteps: [String] {
        guard let primary = primaryErrorEntry else { return [] }
        var removedPrimary = false
        return errors.filter { entry in
            if !removedPrimary && entry == primary {
                removedPrimary = true
                return false
            }
            return true
        }
    }

    var failureStage: String? {
        guard let entry = primaryErrorEntry else { return nil }
        let parsed = Self.parsedError(entry)
        switch parsed.step {
        case "signature":
            guard let code = parsed.code else { return "signature-invalid" }
            switch QuickLookSignatureStatus.classify(status: Int32(code)) {
            case .launchFailed: return "signature-launch"
            case .timeout: return "signature-timeout"
            case .invalid, .valid: return "signature-invalid"
            }
        case "launchservices":
            if parsed.code == -15 { return "launchservices-timeout" }
            if parsed.code == -1 { return "launchservices-launch" }
            return "launchservices"
        case "preview-order":
            return "preview-order"
        case "preview-order-rollback":
            return "preview-order-rollback"
        case "preview-order-readback-failed":
            return "preview-order-readback"
        case "preview-order-unconfirmed":
            return "preview-order-unconfirmed"
        case "preview-order-ledger-failed":
            return "preview-order-ledger"
        case "editor-restore":
            return "editor-restore"
        case "editor-restore-unconfirmed":
            return "editor-restore-unconfirmed"
        case "extension-add":
            return "pluginkit-add"
        case "extension-enable":
            return "pluginkit-use"
        case "extension-enable-unconfirmed":
            return "extension-enable-unconfirmed"
        case "extension-election-read":
            return "extension-election-read"
        case "extension-election-ledger-failed":
            return "extension-election-ledger"
        case "extension-election-ledger-retire-failed":
            return "extension-election-ledger-retire"
        case "extension-election-rollback-failed":
            return "extension-election-rollback"
        case "repair-ledger-lock-busy":
            return "repair-ledger-lock-busy"
        case "repair-ledger-lock-failed":
            return "repair-ledger-lock"
        case "repair-baseline-unrepresentable":
            return "repair-baseline-unrepresentable"
        case "repair-baseline-ledger-failed":
            return "repair-baseline-ledger"
        case "repair-commit-ledger-failed":
            return "repair-commit-ledger"
        case "repair-startup-recovery-unresolved":
            return "repair-startup-recovery"
        case "repair-startup-recovery-divergent-election":
            return "repair-startup-recovery-divergent-election"
        case "cache-reset":
            return "qlmanage-reset"
        default:
            return nil
        }
    }

    var primaryErrorCode: Error? {
        guard let entry = primaryErrorEntry else { return nil }
        if entry == "invalid-app-or-editor-state" {
            return CocoaError(.fileReadNoSuchFile)
        }
        if entry == "preview-order-readback-failed" || entry == "repair-baseline-unrepresentable" {
            return CocoaError(.fileReadCorruptFile)
        }
        if entry == "repair-ledger-lock-busy" {
            return NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        if entry == "preview-order-unconfirmed" || entry == "preview-order-ledger-failed"
            || entry == "extension-election-ledger-failed"
            || entry == "extension-election-ledger-retire-failed"
            || entry == "extension-election-rollback-failed"
            || entry == "repair-ledger-lock-failed"
            || entry == "repair-baseline-ledger-failed"
            || entry == "repair-commit-ledger-failed"
            || entry == "repair-startup-recovery-unresolved"
            || entry == "repair-startup-recovery-divergent-election" {
            return CocoaError(.fileWriteUnknown)
        }
        let parsed = Self.parsedError(entry)
        if parsed.step == "signature" {
            if parsed.code == -15 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)) }
            if parsed.code == -1 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
            return CocoaError(.fileReadCorruptFile)
        }
        if parsed.step == "editor-restore", let code = parsed.code {
            return NSError(domain: NSOSStatusErrorDomain, code: code)
        }
        if parsed.step == "editor-restore-unconfirmed" {
            return CocoaError(.fileWriteUnknown)
        }
        if let code = parsed.code {
            if code == -15 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)) }
            if code == -1 { return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)) }
            // Subprocess exit statuses are not POSIX errno values (H5-21).
            return NSError(domain: "other", code: code)
        }
        return CocoaError(.fileReadUnknown)
    }

    var failureReason: IncidentReason {
        isBundleInvalid ? .resourceUnavailable : .operationFailed
    }
}

enum QuickLookRegistration {
    static let identifier = "com.xykong.Markdown.QuickLook"
    static let types = ["net.daringfireball.markdown", "public.markdown", "net.ia.markdown"]
    typealias Runner = (String, [String]) -> RegistrationCommandResult

    static func savedEditorHandlers() -> [[String: Any]] {
        UserDefaults.standard.persistentDomain(forName: "com.apple.LaunchServices/com.apple.launchservices.secure")?["LSHandlers"] as? [[String: Any]] ?? []
    }

    /// Returns true when persisted LaunchServices `LSHandlers` explicitly assigns `LSHandlerRoleAll`
    /// to FluxMarkdown for `type` with no conflicting non-self role entries.
    static func hasUnambiguousSavedSelfPreference(
        for type: String,
        handlers: [[String: Any]] = savedEditorHandlers()
    ) -> Bool {
        let appIdentifier = "com.xykong.Markdown"
        let entries = handlers.filter { ($0["LSHandlerContentType"] as? String) == type }
        let explicitSelf = entries.contains {
            ($0["LSHandlerRoleAll"] as? String)?.caseInsensitiveCompare(appIdentifier) == .orderedSame
        }
        guard explicitSelf else { return false }
        let roles = entries.flatMap { entry in
            ["LSHandlerRoleAll", "LSHandlerRoleViewer", "LSHandlerRoleEditor", "LSHandlerRoleShell"].compactMap { entry[$0] }
        }
        return roles.allSatisfy { ($0 as? String)?.caseInsensitiveCompare(appIdentifier) == .orderedSame }
    }

    /// Returns true when persisted `LSHandlers` explicitly assigns the specific `role`
    /// (`LSHandlerRoleViewer` or `LSHandlerRoleEditor`) for `type` to a non-self bundle ID.
    static func hasExplicitNonSelfRolePreference(
        for type: String,
        role: LSRolesMask,
        handlers: [[String: Any]] = savedEditorHandlers()
    ) -> Bool {
        let key: String
        if role == .viewer {
            key = "LSHandlerRoleViewer"
        } else if role == .editor {
            key = "LSHandlerRoleEditor"
        } else {
            return false
        }
        let appIdentifier = "com.xykong.Markdown"
        return handlers.contains { entry in
            guard (entry["LSHandlerContentType"] as? String) == type,
                  let bundleID = entry[key] as? String,
                  !bundleID.isEmpty else {
                return false
            }
            return bundleID.caseInsensitiveCompare(appIdentifier) != .orderedSame
        }
    }

    /// Detects LaunchServices absent-app role fallbacks captured while `/Applications/FluxMarkdown.app`
    /// was temporarily removed (e.g. during `brew upgrade` `uninstall delete:`): `.all` still reports
    /// `com.xykong.Markdown` while `.viewer` and/or `.editor` fall back to unrelated installed apps
    /// (such as Xcode or calibre), AND persisted `LSHandlers` positively confirms an unambiguous
    /// `LSHandlerRoleAll == com.xykong.Markdown` preference with no conflicting specific role (#91).
    static func isAbsentAppSelfRoleFallback(
        for type: String,
        all: String?,
        viewer: String?,
        editor: String?,
        handlers: [[String: Any]] = savedEditorHandlers()
    ) -> Bool {
        let appIdentifier = "com.xykong.Markdown"
        guard let all, all.caseInsensitiveCompare(appIdentifier) == .orderedSame else {
            return false
        }
        let hasNonSelfSpecificRole = [viewer, editor].contains { value in
            guard let value, !value.isEmpty else { return false }
            return value.caseInsensitiveCompare(appIdentifier) != .orderedSame
        }
        guard hasNonSelfSpecificRole else { return false }
        return hasUnambiguousSavedSelfPreference(for: type, handlers: handlers)
    }

    static func editorState(current: (String) -> String? = currentEditor,
                            handlers: [[String: Any]] = savedEditorHandlers()) -> [String: String] {
        var state: [String: String] = [:]
        let appIdentifier = "com.xykong.Markdown"
        for type in types {
            // Homebrew removes the old app before invoking the installer. During
            // that gap LaunchServices resolves a fallback (e.g. Xcode), although
            // the user's explicit preference still points to this application.
            // Retain only that unambiguous self preference; never reinterpret a
            // different editor's or a conflicting role-specific preference.
            if hasUnambiguousSavedSelfPreference(for: type, handlers: handlers) {
                state[type] = appIdentifier
            } else if let value = current(type) {
                state[type] = value
            }
        }
        return state
    }

    static func isValidBundleIdentifier(_ value: String) -> Bool {
        // H27-15: Validate exact full-string ASCII bytes matching `[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+`
        // without regex `$`, rejecting trailing `\n`, `\r\n`, Unicode line separators, and non-ASCII.
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 128 else { return false }
        var segmentCount = 1
        var currentSegmentLength = 0
        for byte in bytes {
            if byte == 0x2E { // '.'
                guard currentSegmentLength > 0 else { return false }
                segmentCount += 1
                currentSegmentLength = 0
            } else if (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x5F // '_'
                || byte == 0x2D { // '-'
                currentSegmentLength += 1
            } else {
                return false
            }
        }
        return currentSegmentLength > 0 && segmentCount >= 2
    }

    static func validEditorState(_ state: [String: String]) -> Bool {
        state.allSatisfy { types.contains($0.key) && isValidBundleIdentifier($0.value) }
    }

    static func validEditorRoleMap(_ roles: [String: [String: String]]) -> Bool {
        let validRoleNames: Set<String> = ["all", "viewer", "editor"]
        return roles.allSatisfy { uti, roleMap in
            types.contains(uti)
                && roleMap.allSatisfy { roleName, bundleID in
                    validRoleNames.contains(roleName) && isValidBundleIdentifier(bundleID)
                }
        }
    }

    enum EditorStateCaptureResult: Equatable {
        case valid([String: String])
        case unrepresentable(types: [String])
    }

    enum EditorRoleStateCaptureResult: Equatable {
        case valid([String: [String: String]])
        case unrepresentable(types: [String])
    }

    /// Captures the default Markdown editor snapshot using the EXACT same validation grammar as
    /// `--repair-quicklook` so `--default-md-state` never emits JSON that repair will reject (H24-28).
    /// Absent handlers are omitted cleanly; handlers outside the dotted <=128-byte grammar fail explicitly.
    static func captureValidatedEditorState(
        current: (String) -> String? = currentEditor,
        handlers: [[String: Any]] = savedEditorHandlers()
    ) -> EditorStateCaptureResult {
        let raw = editorState(current: current, handlers: handlers)
        let invalidTypes = raw.keys.filter { !types.contains($0) || !isValidBundleIdentifier(raw[$0] ?? "") }.sorted()
        guard invalidTypes.isEmpty else {
            return .unrepresentable(types: invalidTypes)
        }
        return .valid(raw)
    }

    /// Captures per-role (`all`, `viewer`, `editor`) default Markdown handlers across all supported
    /// Markdown UTIs so split viewer/editor configurations are never flattened (R40 build_scripts_tests F-02).
    static func editorRoleState(
        roleHandlers: (String) -> EditorRoleHandlers = currentRoleHandlers,
        handlers: [[String: Any]] = savedEditorHandlers()
    ) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        let appIdentifier = "com.xykong.Markdown"
        for type in types {
            if hasUnambiguousSavedSelfPreference(for: type, handlers: handlers) {
                result[type] = [
                    "all": appIdentifier,
                    "viewer": appIdentifier,
                    "editor": appIdentifier,
                ]
                continue
            }
            let live = roleHandlers(type)
            var roleMap: [String: String] = [:]
            if let all = live.all { roleMap["all"] = all }
            if let viewer = live.viewer { roleMap["viewer"] = viewer }
            if let editor = live.editor { roleMap["editor"] = editor }
            if !roleMap.isEmpty {
                result[type] = roleMap
            }
        }
        return result
    }

    static func captureValidatedEditorRoleState(
        roleHandlers: (String) -> EditorRoleHandlers = currentRoleHandlers,
        handlers: [[String: Any]] = savedEditorHandlers()
    ) -> EditorRoleStateCaptureResult {
        let raw = editorRoleState(roleHandlers: roleHandlers, handlers: handlers)
        let invalidTypes = raw.keys.filter { uti in
            guard types.contains(uti), let roleMap = raw[uti] else { return true }
            return !roleMap.allSatisfy { roleName, bundleID in
                ["all", "viewer", "editor"].contains(roleName) && isValidBundleIdentifier(bundleID)
            }
        }.sorted()
        guard invalidTypes.isEmpty else {
            return .unrepresentable(types: invalidTypes)
        }
        return .valid(raw)
    }

    /// Parses either a legacy flat `[uti: bundleID]` `--editor-state` JSON object or a role-aware
    /// `{"format":"role-handlers","schemaVersion":1,"roles":{...}}` payload (R40 F-02).
    static func parseExplicitEditorStateArgument(
        _ json: String
    ) -> (flatEditors: [String: String]?, roleMap: [String: [String: String]]?)? {
        guard let data = json.data(using: .utf8),
              let rawObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let format = rawObj["format"] as? String, format == "role-handlers" {
            guard Set(rawObj.keys) == Set(["format", "schemaVersion", "roles"]),
                  strictInt(rawObj["schemaVersion"]) == 1,
                  let roles = rawObj["roles"] as? [String: [String: String]],
                  validEditorRoleMap(roles) else {
                return nil
            }
            var flat: [String: String] = [:]
            for (uti, roleDict) in roles {
                if let primary = roleDict["all"] ?? roleDict["editor"] ?? roleDict["viewer"] {
                    flat[uti] = primary
                }
            }
            return (flatEditors: flat, roleMap: roles)
        }
        guard let flat = rawObj as? [String: String], validEditorState(flat) else {
            return nil
        }
        return (flatEditors: flat, roleMap: nil)
    }

    struct EditorRoleHandlers: Equatable {
        var all: String?
        var viewer: String?
        var editor: String?
    }

    static func currentEditor(_ type: String) -> String? {
        LSCopyDefaultRoleHandlerForContentType(type as CFString, .all)?.takeRetainedValue() as String?
    }

    static func currentRoleHandler(_ type: String, role: LSRolesMask) -> String? {
        LSCopyDefaultRoleHandlerForContentType(type as CFString, role)?.takeRetainedValue() as String?
    }

    static func currentRoleHandlers(_ type: String) -> EditorRoleHandlers {
        EditorRoleHandlers(
            all: currentEditor(type),
            viewer: currentRoleHandler(type, role: .viewer),
            editor: currentRoleHandler(type, role: .editor)
        )
    }

    static func setEditor(_ type: String, _ editor: String) -> OSStatus {
        LSSetDefaultRoleHandlerForContentType(type as CFString, .all, editor as CFString)
    }

    static func setRoleHandler(_ type: String, role: LSRolesMask, _ editor: String) -> OSStatus {
        LSSetDefaultRoleHandlerForContentType(type as CFString, role, editor as CFString)
    }

    static func restoreEditors(_ state: [String: String],
                               expectedCurrent: String? = nil,
                               current: (String) -> String? = currentEditor,
                               set: (String, String) -> OSStatus = setEditor) -> [String] {
        state.keys.sorted().compactMap { type in
            let expected = state[type]!
            let observed = current(type)
            if observed?.caseInsensitiveCompare(expected) == .orderedSame { return nil }
            // When preserving concurrent user editor changes (H7-02, B7-17), re-check that the
            // current handler is still `expectedCurrent` (FluxMarkdown) before writing so a user
            // switch A -> FluxMarkdown -> B (or unknown/nil handler) is never reverted to A.
            if let expectedCurrent {
                guard let observed, observed.caseInsensitiveCompare(expectedCurrent) == .orderedSame else {
                    return nil
                }
            }
            let status = set(type, expected)
            guard status == noErr else { return "editor-restore:\(status)" }
            return current(type)?.caseInsensitiveCompare(expected) == .orderedSame ? nil : "editor-restore-unconfirmed"
        }
    }

    static let defaultMaxOutputBytes = 2 * 1024 * 1024

    static func run(_ executable: String, _ arguments: [String]) -> RegistrationCommandResult {
        run(executable, arguments, timeout: 15, maxOutputBytes: defaultMaxOutputBytes, mergeStderr: true)
    }

    /// Captures stdout separately from stderr so stderr diagnostics never corrupt structured JSON stdout (H10-28).
    static func runStdoutOnly(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval = 15,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) -> RegistrationCommandResult {
        run(executable, arguments, timeout: timeout, maxOutputBytes: maxOutputBytes, mergeStderr: false)
    }

    static func run(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval,
        maxOutputBytes: Int = defaultMaxOutputBytes,
        mergeStderr: Bool = true
    ) -> RegistrationCommandResult {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        if mergeStderr {
            process.standardError = pipe
        } else {
            process.standardError = FileHandle.nullDevice
        }

        let lock = NSLock()
        var buffer = Data()
        var timedOut = false
        var outputTruncated = false
        var readError = false
        var readerFinished = false
        let readHandle = pipe.fileHandleForReading
        let readFD = readHandle.fileDescriptor
        let exited = DispatchSemaphore(value: 0)
        let eofSem = DispatchSemaphore(value: 0)

        // Make read end non-blocking and drive all reading through one DispatchSource bounded by
        // the exact same wall-clock deadline as the process, so an inherited silent grandchild
        // keeping stdout open can never block past `timeout`.
        let flags = Darwin.fcntl(readFD, F_GETFL)
        if flags >= 0 {
            _ = Darwin.fcntl(readFD, F_SETFL, flags | O_NONBLOCK)
        }
        let readQueue = DispatchQueue(label: "com.xykong.Markdown.QuickLookRegistration.PipeReader", qos: .utility)
        let readSource = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: readQueue)

        func finishReaderLocked() {
            guard !readerFinished else { return }
            readerFinished = true
            eofSem.signal()
        }

        readSource.setEventHandler {
            var temp = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(readFD, &temp, temp.count)
                if n > 0 {
                    var overflowed = false
                    lock.lock()
                    let remaining = max(0, maxOutputBytes - buffer.count)
                    if remaining > 0 {
                        buffer.append(temp, count: min(n, remaining))
                    }
                    // Mark truncation ONLY when bytes arrive strictly beyond `maxOutputBytes` (H22-21),
                    // keeping exact-boundary complete output clean while rejecting discarded tails.
                    if n > remaining {
                        outputTruncated = true
                        overflowed = true
                    }
                    lock.unlock()
                    if overflowed {
                        readSource.cancel()
                        return
                    }
                } else if n == 0 {
                    readSource.cancel()
                    return
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    if errno == EINTR { continue }
                    lock.lock()
                    readError = true
                    lock.unlock()
                    readSource.cancel()
                    return
                }
            }
        }
        readSource.setCancelHandler {
            try? readHandle.close()
            lock.lock()
            finishReaderLocked()
            lock.unlock()
        }

        process.terminationHandler = { _ in
            exited.signal()
        }

        readSource.resume()
        do {
            try process.run()
            // Close parent's copy of the write end so EOF arrives promptly when the child exits.
            try? pipe.fileHandleForWriting.close()
        } catch {
            readSource.cancel()
            _ = eofSem.wait(timeout: .now() + 0.5)
            return RegistrationCommandResult(status: -1, output: "command-unavailable")
        }

        let deadline = DispatchTime.now() + timeout
        if exited.wait(timeout: deadline) == .timedOut {
            lock.lock()
            timedOut = true
            lock.unlock()
            if process.isRunning {
                process.terminate()
                if exited.wait(timeout: .now() + 0.5) == .timedOut && process.isRunning {
                    let pid = process.processIdentifier
                    if pid > 0 {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                    _ = exited.wait(timeout: .now() + 0.5)
                }
            }
            readSource.cancel()
            _ = eofSem.wait(timeout: .now() + 0.5)
        } else {
            // Child exited normally: bound any remaining pipe drain (e.g. inherited background writer)
            // by the remaining deadline instead of blocking forever.
            if eofSem.wait(timeout: deadline) == .timedOut {
                lock.lock()
                timedOut = true
                lock.unlock()
                readSource.cancel()
                _ = eofSem.wait(timeout: .now() + 0.5)
            }
        }

        lock.lock()
        let finalData = buffer
        let wasTimedOut = timedOut
        let wasTruncated = outputTruncated
        let hadReadError = readError
        lock.unlock()

        let status: Int32 = wasTimedOut ? -15 : process.terminationStatus
        return RegistrationCommandResult(
            status: status,
            output: String(decoding: finalData, as: UTF8.self),
            outputTruncated: wasTruncated,
            readError: hadReadError
        )
    }

    /// Strict CFBoolean check rejecting integer `0`/`1` `NSNumber` values that Swift would
    /// otherwise bridge to `Bool` via `as? Bool` (H22-25).
    internal static func strictBool(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            return CFGetTypeID(num) == CFBooleanGetTypeID() ? num.boolValue : nil
        }
        return raw as? Bool
    }

    /// Strict integer check rejecting bridged `CFBoolean` values (H22-20).
    internal static func strictInt(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            let doubleVal = num.doubleValue
            guard doubleVal.isFinite, floor(doubleVal) == doubleVal else { return nil }
            return num.intValue
        }
        return raw as? Int
    }

    enum SavedOrderState: Equatable {
        case absent
        case valid([String])
        case unreadable
    }

    enum SavedBoolState: Equatable {
        case absent
        case valid(Bool)
        case unreadable
    }

    struct OrderPreferencesSnapshot: Equatable {
        var displayOrder: SavedOrderState
        var userHasOrdered: SavedBoolState
    }

    static func isBenignSpotlightScanWarning(_ command: RegistrationCommandResult) -> Bool {
        // Never downgrade a timeout (-15), launch failure (-1), or truncated/errored output to a warning (H5-14, H22-21).
        guard command.status > 0, command.isOutputComplete else { return false }
        let nonEmptyLines = command.output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !nonEmptyLines.isEmpty else { return false }
        let exactCodePattern = #"(?<![0-9])-10822(?![0-9])"#
        let anyNegativeCodeRegex = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])-[0-9]+(?![0-9])"#)
        let fatalTokens = [
            "permission denied", "operation not permitted", "access denied", "not permitted",
            "cannot open", "corrupt", "registration failed", "failed to register",
            "cannot register", "unable to register", "invalid"
        ]
        let saw10822 = nonEmptyLines.contains {
            $0.range(of: exactCodePattern, options: .regularExpression) != nil
        }
        guard saw10822 else { return false }
        // Reject mixed failure output where an unrelated error line, second error code, or
        // separate failure clause accompanied -10822 (H9-22, H22-28).
        return nonEmptyLines.allSatisfy { line in
            let lower = line.lowercased()
            if fatalTokens.contains(where: { lower.contains($0) }) { return false }
            // Reject ANY negative numeric code other than -10822 on any line (e.g. "(-50)", "-108220").
            if let regex = anyNegativeCodeRegex {
                let nsLine = line as NSString
                let matches = regex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
                for match in matches {
                    if nsLine.substring(with: match.range) != "-10822" {
                        return false
                    }
                }
            }
            if line.range(of: exactCodePattern, options: .regularExpression) != nil {
                // Reject multi-clause lines carrying an unrelated failure clause alongside -10822 (H22-28).
                let clauses = line.split(whereSeparator: { $0 == ";" || $0 == "|" })
                for clause in clauses {
                    let clauseStr = String(clause)
                    let clauseLower = clauseStr.lowercased()
                    if clauseStr.range(of: exactCodePattern, options: .regularExpression) == nil {
                        let hasOtherFailure = clauseLower.contains("error")
                            || clauseLower.contains("failed")
                            || clauseLower.contains("denied")
                            || clauseLower.contains("unable")
                        if hasOtherFailure { return false }
                    }
                }
                let recognizedContext = lower.contains("scan")
                    || lower.contains("throttl")
                    || lower.contains("spotlight")
                    || lower.contains("lsregister")
                    || lower.contains("server")
                    || lower.contains("klsservercommunicationerr")
                return recognizedContext
            }
            // Only pure informational Spotlight throttle lines without error/failure keywords may accompany -10822.
            return lower.contains("throttl")
                && !lower.contains("error")
                && !lower.contains("failed")
                && !lower.contains("denied")
                && !lower.contains("unable")
        }
    }

    /// A host/installer operation, never run by the sandboxed extension.
    /// Legacy convenience wrapper preserving compatibility with callers supplying explicit editors and order.
    static func repair(appURL: URL, editors: [String: String], order: [String],
                       ledgerURL: URL? = nil,
                       runner: Runner = run,
                       restore: ([String: String]) -> [String] = { restoreEditors($0) }) -> QuickLookRepairResult {
        repair(appURL: appURL, editors: editors, orderState: order.isEmpty ? .absent : .valid(order), ledgerURL: ledgerURL, runner: runner, restore: restore)
    }

    static func repair(appURL: URL, editors: [String: String], orderState: SavedOrderState,
                       ledgerURL: URL? = nil,
                       runner: Runner = run,
                       restore: ([String: String]) -> [String] = { restoreEditors($0) }) -> QuickLookRepairResult {
        // Track simulated preference writes in memory for callers that pass a static `orderState` + mock `runner`.
        var simulated = OrderPreferencesSnapshot(displayOrder: orderState, userHasOrdered: .absent)
        return withoutActuallyEscaping(runner) { escapingRunner in
            withoutActuallyEscaping(restore) { escapingRestore in
                let wrappedRunner: Runner = { executable, args in
                    let res = escapingRunner(executable, args)
                    if executable == "/usr/bin/defaults", res.status == 0, args.count >= 3,
                       args[1] == "com.apple.preferences.extensions.QuickLook" {
                        if args[0] == "write" && args[2] == "displayOrder" && args.count >= 4 && args[3] == "-array" {
                            simulated.displayOrder = .valid(Array(args.dropFirst(4)))
                        } else if args[0] == "delete" && args[2] == "displayOrder" {
                            simulated.displayOrder = .absent
                        } else if args[0] == "write" && args[2] == "userHasOrdered" && args.count >= 5 && args[3] == "-bool" {
                            simulated.userHasOrdered = .valid(args[4] == "true")
                        } else if args[0] == "delete" && args[2] == "userHasOrdered" {
                            simulated.userHasOrdered = .absent
                        }
                    }
                    return res
                }
                return repair(
                    appURL: appURL,
                    explicitEditors: editors,
                    captureEditors: { editors },
                    currentEditorProvider: { editors[$0] },
                    orderSnapshotProvider: { simulated },
                    runner: wrappedRunner,
                    restore: escapingRestore,
                    preserveConcurrentExplicitEditors: false,
                    verifyAmbiguousLSReadback: false,
                    ledgerURL: ledgerURL
                )
            }
        }
    }

    /// Test override for the durable GUI repair ledger path so XCTest never writes to live App Support (H14-03).
    static var defaultLedgerURLForTesting: URL? = nil

    /// Test override for the stable per-user global Quick Look repair lock file (H17-09).
    static var globalRepairLockURLForTesting: URL? = nil

    /// Test override for the monotonic lock acquisition budget in seconds (defaults to 15s) (H17-10).
    static var lockAcquireTimeoutForTesting: TimeInterval? = nil

    /// Maximum permitted serialized Quick Look repair ledger size in bytes (H22-27, H23-16).
    static let maxLedgerBytes = 256 * 1024

    /// Bounded upper cap used ONLY when recovering a valid schema v2 ledger already produced above
    /// `maxLedgerBytes` by an earlier version; garbage/corrupted oversized files still fail closed (H23-16).
    private static let maxLegacyOversizedLedgerRecoveryBytes = 2 * 1024 * 1024

    /// Default monotonic wall-clock deadline for bounded ledger reads (H22-27).
    static let defaultLedgerReadTimeoutSeconds: TimeInterval = 5.0

    /// Test override for the bounded ledger read deadline (H22-27).
    static var ledgerReadTimeoutForTesting: TimeInterval? = nil

    /// Test override for bounded regular-file ledger reads (`(url, maxBytes) -> LedgerReadResult`) (H22-27).
    static var ledgerFileReaderForTesting: ((URL, Int) -> LedgerReadResult)? = nil

    enum LedgerReadResult: Equatable {
        case missing
        case data(Data)
        case unreadable
    }

    /// Reads a Quick Look repair ledger through a single bounded regular-file reader capped at
    /// `maxLedgerBytes` and bounded by a monotonic wall-clock deadline, distinguishing missing
    /// (`ENOENT`) from symlinks, oversized files, stalled reads, or I/O errors without allocating
    /// unbounded memory or mutating the file (H22-27).
    private static func readBoundedLedgerFile(at url: URL, maxBytes: Int) -> LedgerReadResult {
        let budget = max(0.02, ledgerReadTimeoutForTesting ?? defaultLedgerReadTimeoutSeconds)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(budget * 1_000_000_000.0)
        let customReader = ledgerFileReaderForTesting

        let done = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var outcome: LedgerReadResult = .unreadable
        DispatchQueue.global(qos: .utility).async {
            let value: LedgerReadResult
            if let customReader {
                value = customReader(url, maxBytes)
            } else {
                value = performBoundedRegularFileRead(at: url, maxBytes: maxBytes, deadlineUptimeNs: deadlineNs)
            }
            resultLock.lock()
            outcome = value
            resultLock.unlock()
            done.signal()
        }
        if done.wait(timeout: .now() + budget) == .timedOut {
            return .unreadable
        }
        resultLock.lock()
        let finalOutcome = outcome
        resultLock.unlock()
        return finalOutcome
    }

    internal static func readBoundedLedgerFile(at url: URL) -> LedgerReadResult {
        readBoundedLedgerFile(at: url, maxBytes: maxLedgerBytes)
    }

    private static func performBoundedRegularFileRead(
        at url: URL,
        maxBytes: Int,
        deadlineUptimeNs: UInt64
    ) -> LedgerReadResult {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            return (errno == ENOENT) ? .missing : .unreadable
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            return .unreadable
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .unreadable
        }
        guard st.st_size >= 0 && st.st_size <= Int64(maxBytes) else {
            return .unreadable
        }

        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), maxBytes))
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            if DispatchTime.now().uptimeNanoseconds >= deadlineUptimeNs {
                return .unreadable
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                if data.count + n > maxBytes {
                    return .unreadable
                }
                data.append(chunk, count: n)
            } else if n == 0 {
                return .data(data)
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadlineUptimeNs { return .unreadable }
                usleep(2_000)
                continue
            } else {
                return .unreadable
            }
        }
    }

    private static func ledgerPathNeedsInspection(at url: URL) -> Bool {
        if ledgerFileReaderForTesting != nil { return true }
        var st = stat()
        if Darwin.lstat(url.path, &st) == 0 { return true }
        return errno != ENOENT
    }

    static func resolvedDefaultGUILedgerURL() -> URL {
        if let testURL = defaultLedgerURLForTesting {
            return testURL
        }
        if FeedbackPanelStyle.isRunningUnderXCTest {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("flux-ql-xctest-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
                .appendingPathComponent("QuickLookRepairLedger.json")
        }
        return SharedPreferenceStore.applicationSupportDirectory()
            .appendingPathComponent("QuickLookRepairLedger.json")
    }

    /// Stable per-user lock path shared across ALL Quick Look repairs and reconciliations
    /// regardless of ledger destination (`FLUX_QL_CHANGE_LEDGER` vs default GUI ledger) so
    /// two repairs writing different journals can never concurrently mutate the same LaunchServices
    /// handlers, plugin election, or Quick Look preferences (H17-09).
    /// Distinct from installer's `FLUX_QL_USER_LOCK_FILE` so an outer `install.sh` holding
    /// `ql-transaction.flock` while invoking `--repair-quicklook` never self-deadlocks.
    static func resolvedGlobalRepairLockURL() -> URL {
        if let testLockURL = globalRepairLockURLForTesting {
            return testLockURL
        }
        return resolvedDefaultGUILedgerURL()
            .deletingLastPathComponent()
            .appendingPathComponent("QuickLookRepairGlobal.lock")
    }

    /// Deadline-capable in-process mutex so a stuck lock holder in the same process cannot hang
    /// subsequent repairs or startup recovery indefinitely (H17-10).
    private final class TimedMutex {
        private let condition = NSCondition()
        private var held = false

        func lock(until deadlineUptimeNs: UInt64) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            while held {
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadlineUptimeNs {
                    return false
                }
                let remainingNs = deadlineUptimeNs - now
                let stepSeconds = min(0.05, Double(remainingNs) / 1_000_000_000.0)
                _ = condition.wait(until: Date(timeIntervalSinceNow: max(0.001, stepSeconds)))
            }
            held = true
            return true
        }

        func unlock() {
            condition.lock()
            held = false
            condition.signal()
            condition.unlock()
        }
    }

    /// Cross-process + in-process locks protecting the stable per-user Quick Look repair boundary
    /// and optional per-ledger file in fixed canonical order (H15-10, H17-09, H17-10).
    private static let ledgerProcessLockGuard = NSLock()
    private static var ledgerLocksByPath: [String: TimedMutex] = [:]

    private static func inProcessTimedLock(for lockFileURL: URL) -> TimedMutex {
        let key = lockFileURL.standardizedFileURL.path
        ledgerProcessLockGuard.lock()
        defer { ledgerProcessLockGuard.unlock() }
        if let existing = ledgerLocksByPath[key] {
            return existing
        }
        let created = TimedMutex()
        ledgerLocksByPath[key] = created
        return created
    }

    private enum SingleLockAcquireResult {
        case acquired(Int32)
        case busy
        case failed
    }

    private static func acquireNonBlockingFileLock(
        at lockFileURL: URL,
        createParentDirectory: Bool,
        deadlineUptimeNs: UInt64
    ) -> SingleLockAcquireResult {
        if createParentDirectory {
            try? FileManager.default.createDirectory(
                at: lockFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let fd = Darwin.open(lockFileURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            return .failed
        }
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return .acquired(fd)
            }
            let err = errno
            if err == EINTR {
                if DispatchTime.now().uptimeNanoseconds >= deadlineUptimeNs {
                    Darwin.close(fd)
                    return .busy
                }
                continue
            }
            if err == EWOULDBLOCK || err == EAGAIN {
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadlineUptimeNs {
                    Darwin.close(fd)
                    return .busy
                }
                let remainingNs = deadlineUptimeNs - now
                let sleepMicros = UInt32(min(25_000, max(1_000, remainingNs / 1_000)))
                usleep(sleepMicros)
                continue
            }
            Darwin.close(fd)
            return .failed
        }
    }

    private enum CoordinatedLedgerLockScope: Equatable {
        case global
        case ledger
    }

    private enum CoordinatedLedgerLockOutcome<T> {
        case acquired(T)
        case lockBusy(scope: CoordinatedLedgerLockScope)
        case lockFailed(scope: CoordinatedLedgerLockScope)
    }

    /// Optional test override for inherited global lock FD handoff (`build_scripts_tests` F-04).
    static var inheritedGlobalLockFDForTesting: Int32?

    /// Verifies that `inheritedFD` refers to the EXACT same regular file inode as `globalLockURL`
    /// AND that `inheritedFD`'s open file description currently owns an active exclusive `flock`.
    /// Fails closed (returns `false`) on any mismatch, symlink, unlocked FD, or lock held by another
    /// open file description so unrelated external repairs remain strictly serialized (R41 F-04).
    private static func verifyInheritedGlobalLockOwnership(fd inheritedFD: Int32, globalLockURL: URL) -> Bool {
        guard inheritedFD >= 3 else { return false }
        var fdStat = stat()
        var pathStat = stat()
        guard Darwin.fstat(inheritedFD, &fdStat) == 0,
              Darwin.lstat(globalLockURL.path, &pathStat) == 0,
              (fdStat.st_mode & S_IFMT) == S_IFREG,
              (pathStat.st_mode & S_IFMT) == S_IFREG,
              fdStat.st_dev == pathStat.st_dev,
              fdStat.st_ino == pathStat.st_ino else {
            return false
        }
        // Step 1: Open a fresh independent open file description to `globalLockURL` and confirm
        // non-blocking LOCK_EX fails with EWOULDBLOCK/EAGAIN (proving an exclusive flock is held).
        let probeFD = Darwin.open(globalLockURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard probeFD >= 0 else { return false }
        let probeResult = flock(probeFD, LOCK_EX | LOCK_NB)
        let probeErrno = errno
        if probeResult == 0 {
            // Nobody held LOCK_EX on `globalLockURL` -> inherited FD was NOT locked; reject handoff.
            _ = flock(probeFD, LOCK_UN)
            Darwin.close(probeFD)
            return false
        }
        Darwin.close(probeFD)
        guard probeErrno == EWOULDBLOCK || probeErrno == EAGAIN else {
            return false
        }
        // Step 2: Re-confirm LOCK_EX on `inheritedFD`'s open file description. On macOS/BSD,
        // `flock` binds to the open file description shared across fork/exec, so re-locking the
        // owning description returns 0 immediately whereas an unlocked FD competing with another
        // process's lock returns EWOULDBLOCK.
        return flock(inheritedFD, LOCK_EX | LOCK_NB) == 0
    }

    private static func withCoordinatedLedgerLock<T>(
        for ledgerURL: URL,
        createParentDirectory: Bool,
        timeoutSeconds: TimeInterval? = nil,
        body: () -> T
    ) -> CoordinatedLedgerLockOutcome<T> {
        let budgetSeconds = max(0.02, lockAcquireTimeoutForTesting ?? timeoutSeconds ?? 15.0)
        let budgetNs = UInt64(budgetSeconds * 1_000_000_000.0)
        let deadlineUptimeNs = DispatchTime.now().uptimeNanoseconds &+ budgetNs

        let globalLockURL = resolvedGlobalRepairLockURL().standardizedFileURL
        let perLedgerLockURL = URL(fileURLWithPath: ledgerURL.standardizedFileURL.path + ".lock").standardizedFileURL

        // Always acquire the stable per-user global repair lock FIRST, then the per-ledger lock
        // (when distinct) in fixed canonical order under one shared monotonic deadline (H17-09, H17-10).
        let globalMutex = inProcessTimedLock(for: globalLockURL)
        guard globalMutex.lock(until: deadlineUptimeNs) else {
            return .lockBusy(scope: .global)
        }
        defer { globalMutex.unlock() }

        let inheritedFD: Int32? = {
            if let testFD = inheritedGlobalLockFDForTesting {
                return testFD
            }
            if let raw = ProcessInfo.processInfo.environment["FLUX_QL_GLOBAL_LOCK_INHERITED_FD"],
               let parsed = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsed >= 3 {
                return parsed
            }
            return nil
        }()

        let globalFD: Int32?
        if let inheritedFD, verifyInheritedGlobalLockOwnership(fd: inheritedFD, globalLockURL: globalLockURL) {
            // Verified single-owner handoff from parent installer holding LOCK_EX on this inode;
            // parent retains unlock/close responsibility so sibling processes remain serialized.
            globalFD = nil
        } else {
            switch acquireNonBlockingFileLock(at: globalLockURL, createParentDirectory: true, deadlineUptimeNs: deadlineUptimeNs) {
            case .acquired(let fd):
                globalFD = fd
            case .busy:
                return .lockBusy(scope: .global)
            case .failed:
                return .lockFailed(scope: .global)
            }
        }
        defer {
            if let globalFD {
                _ = flock(globalFD, LOCK_UN)
                Darwin.close(globalFD)
            }
        }

        if perLedgerLockURL.path != globalLockURL.path {
            let ledgerMutex = inProcessTimedLock(for: perLedgerLockURL)
            guard ledgerMutex.lock(until: deadlineUptimeNs) else {
                return .lockBusy(scope: .ledger)
            }
            defer { ledgerMutex.unlock() }

            let ledgerFD: Int32
            switch acquireNonBlockingFileLock(at: perLedgerLockURL, createParentDirectory: createParentDirectory, deadlineUptimeNs: deadlineUptimeNs) {
            case .acquired(let fd):
                ledgerFD = fd
            case .busy:
                return .lockBusy(scope: .ledger)
            case .failed:
                return .lockFailed(scope: .ledger)
            }
            defer {
                _ = flock(ledgerFD, LOCK_UN)
                Darwin.close(ledgerFD)
            }
            return .acquired(body())
        }

        return .acquired(body())
    }

    private struct SingleUTIRoleRestoreOutcome {
        var errors: [String]
        /// Previously-absent specific roles (`.viewer` / `.editor` where the pre-registration role
        /// was `nil` and `LSHandlers` has no explicit non-self preference for that role) where
        /// LaunchServices refused to bind the synthesized `targetAll` fallback (returning `paramErr`
        /// `-50` or leaving the role on FluxMarkdown) while `.all` and any originally-present
        /// sibling role stayed preserved on non-self apps (#91, #92).
        var acceptedUnassignableAbsentRoles: Set<UInt32>
    }

    /// Shared per-UTI role restoration helper used by BOTH startup recovery and normal repair so
    /// when a combined `.all` write is inapplicable OR leaves an individual `.viewer`/`.editor` role
    /// still hijacked by FluxMarkdown, each individual role is re-read and restored safely while
    /// preserving independent third-party handlers (H16-06, H17-28).
    private static func restoreSingleUTIRoles(
        uti: String,
        targetAll: String?,
        targetViewer: String?,
        targetEditor: String?,
        roleHandlersProvider: (String) -> EditorRoleHandlers,
        setRoleHandlerProvider: (String, LSRolesMask, String) -> OSStatus,
        savedHandlers: [[String: Any]] = [],
        onHandlerWritten: ((String) -> Void)? = nil
    ) -> SingleUTIRoleRestoreOutcome {
        let appIdentifier = "com.xykong.Markdown"
        @inline(__always) func sameApp(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case let (a?, b?): return a.caseInsensitiveCompare(b) == .orderedSame
            case (nil, nil): return true
            default: return false
            }
        }
        @inline(__always) func isSelfApp(_ value: String?) -> Bool {
            value?.caseInsensitiveCompare(appIdentifier) == .orderedSame
        }

        let live = roleHandlersProvider(uti)
        let hasDistinctRoles: Bool = {
            if let v = targetViewer, let e = targetEditor, !sameApp(v, e) { return true }
            if let a = targetAll, let v = targetViewer, !sameApp(v, a) { return true }
            if let a = targetAll, let e = targetEditor, !sameApp(e, a) { return true }
            if let liveE = live.editor, !isSelfApp(liveE), let a = targetAll, !sameApp(liveE, a) { return true }
            if let liveV = live.viewer, !isSelfApp(liveV), let a = targetAll, !sameApp(liveV, a) { return true }
            return false
        }()

        var errors: [String] = []
        var acceptedAbsentRoles: Set<UInt32> = []
        if !hasDistinctRoles,
           let priorAll = targetAll, !isSelfApp(priorAll),
           isSelfApp(live.all) {
            let st = setRoleHandlerProvider(uti, .all, priorAll)
            onHandlerWritten?(priorAll)
            if st != noErr {
                errors.append("editor-restore:\(st)")
            } else {
                let verify = roleHandlersProvider(uti)
                if !sameApp(verify.all, priorAll) {
                    errors.append("editor-restore-unconfirmed")
                }
                // Re-read and verify `.viewer` and `.editor` after `.all` write: if either role
                // remained hijacked by FluxMarkdown (e.g. a setter or LaunchServices only updated
                // `.all`), fall through to restore remaining hijacked roles individually (H17-28).
                let viewerTarget = targetViewer ?? priorAll
                let editorTarget = targetEditor ?? priorAll
                let viewerStillHijacked = !isSelfApp(viewerTarget) && isSelfApp(verify.viewer)
                let editorStillHijacked = !isSelfApp(editorTarget) && isSelfApp(verify.editor)
                if !viewerStillHijacked && !editorStillHijacked {
                    return SingleUTIRoleRestoreOutcome(errors: errors, acceptedUnassignableAbsentRoles: acceptedAbsentRoles)
                }
            }
        }

        let roleTargets: [(LSRolesMask, String?, Bool)] = [
            (.viewer, targetViewer ?? targetAll, targetViewer == nil),
            (.editor, targetEditor ?? targetAll, targetEditor == nil),
        ]
        for (role, expected, wasAbsentBefore) in roleTargets {
            guard let expected, !isSelfApp(expected) else { continue }
            let freshLive = roleHandlersProvider(uti)
            let current = (role == .viewer) ? freshLive.viewer : freshLive.editor
            let roleHijacked = isSelfApp(current) || (current == nil && isSelfApp(freshLive.all))
            guard roleHijacked else { continue }
            let st = setRoleHandlerProvider(uti, role, expected)
            onHandlerWritten?(expected)
            let verify = roleHandlersProvider(uti)
            let verifiedRole = (role == .viewer) ? verify.viewer : verify.editor

            // #91 / #92: Editor-only apps (such as Microsoft Word or Sublime Text) often leave
            // `.viewer` absent (`nil`) while owning `.all`/`.editor`. After registering FluxMarkdown,
            // LaunchServices naturally fills the empty `.viewer` role with FluxMarkdown while
            // keeping `.all`/`.editor` intact, and rejects assigning the Editor-only `targetAll`
            // into `.viewer` with `paramErr` (-50) or by leaving `.viewer` unchanged. When the role
            // was absent before registration, has no explicit non-self `LSHandlers` entry, and `.all`
            // plus any originally-present sibling role stay non-self, accept it without rolling back.
            let siblingTarget = (role == .viewer) ? targetEditor : targetViewer
            let verifySibling = (role == .viewer) ? verify.editor : verify.viewer
            let siblingPreserved = (siblingTarget == nil)
                || isSelfApp(siblingTarget)
                || (verifySibling != nil && !isSelfApp(verifySibling))
            let allPreserved = (verify.all != nil && !isSelfApp(verify.all))
            let canAcceptUnassignableAbsentRole = wasAbsentBefore
                && isSelfApp(current)
                && allPreserved
                && siblingPreserved
                && !hasExplicitNonSelfRolePreference(for: uti, role: role, handlers: savedHandlers)

            if st != noErr {
                if st == OSStatus(paramErr) && canAcceptUnassignableAbsentRole {
                    acceptedAbsentRoles.insert(role.rawValue)
                } else {
                    errors.append("editor-restore:\(st)")
                }
            } else if !sameApp(verifiedRole, expected) {
                if isSelfApp(verifiedRole) && canAcceptUnassignableAbsentRole {
                    acceptedAbsentRoles.insert(role.rawValue)
                } else {
                    errors.append("editor-restore-unconfirmed")
                }
            }
        }
        return SingleUTIRoleRestoreOutcome(errors: errors, acceptedUnassignableAbsentRoles: acceptedAbsentRoles)
    }

    enum StartupReconciliationOutcome: Equatable {
        case reconciled
        case divergentDisabledElection
        case unresolved
    }

    private enum PluginElectionRollbackOutcome: Equatable {
        case reconciled
        case divergentDisabledElection
        case unresolved
    }

    /// Unified plugin election rollback check used by BOTH startup recovery and immediate repair
    /// failure rollback. For a prior `"disabled"` state, an empty (`"absent"`) pluginkit listing
    /// never retires the pending rollback without verified restoration (H15-11, H16-07).
    /// When the original installation is confirmed gone (`ENOENT`) and `pluginkit` reports a sole
    /// relocated copy matching `relocatedExtension` that already satisfies `priorElection`, retires
    /// the already-satisfied rollback without mutating any election (H29-13).
    /// Distinguishes a verified divergent `"disabled"` election on the exact expected extension from
    /// ambiguous/unreadable states so users who deliberately disabled the extension in System Settings
    /// can explicitly retire recovery while keeping their disabled choice (H-15).
    private static func reconcilePluginElectionRollback(
        priorElection: String,
        expectedExtension: URL?,
        relocatedExtension: URL? = nil,
        acceptDivergentDisabledElection: Bool = false,
        runner: Runner
    ) -> PluginElectionRollbackOutcome {
        func matchesPrior(_ state: String) -> Bool {
            if priorElection == "default" || priorElection == "absent" {
                return state == "default" || state == "absent"
            }
            return state == priorElection
        }
        let query = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
        guard query.status == 0, query.isOutputComplete else { return .unresolved }
        let liveState = classifyPluginElection(query.output, expectedExtension: expectedExtension)
        if matchesPrior(liveState) {
            return .reconciled
        }
        if liveState == "unmatched",
           let expectedExtension,
           let relocatedExtension {
            // H29-13: Strict path check stays mandatory for mutations. ONLY retire an already-satisfied
            // rollback when the original installation is confirmed absent (`ENOENT`), pluginkit
            // reports exactly ONE registered copy (zero ambiguity), and that sole copy matches
            // `relocatedExtension` and already satisfies `priorElection`.
            var st = stat()
            let originalGone = expectedExtension.withUnsafeFileSystemRepresentation { p -> Bool in
                guard let p else { return false }
                return Darwin.lstat(p, &st) != 0 && errno == ENOENT
            }
            if originalGone {
                let allEntries = query.output.split(separator: "\n").filter { matchesExpectedPluginIdentifier($0) }
                if allEntries.count == 1 {
                    let relocatedState = classifyPluginElection(query.output, expectedExtension: relocatedExtension)
                    if matchesPrior(relocatedState) {
                        return .reconciled
                    }
                    if relocatedState == "disabled" && priorElection != "disabled" {
                        return acceptDivergentDisabledElection ? .reconciled : .divergentDisabledElection
                    }
                }
            }
        }
        if liveState == "enabled" {
            let targetMode = (priorElection == "disabled") ? "ignore" : "default"
            let rollbackCmd = runner("/usr/bin/pluginkit", ["-e", targetMode, "-i", identifier])
            let verifyCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
            let postState = (verifyCmd.status == 0 && verifyCmd.isOutputComplete)
                ? classifyPluginElection(verifyCmd.output, expectedExtension: expectedExtension)
                : "read-failed"
            return (rollbackCmd.status == 0 && verifyCmd.status == 0 && verifyCmd.isOutputComplete && matchesPrior(postState))
                ? .reconciled
                : .unresolved
        }
        // H-15: Verified exact-copy `disabled` election when prior election was `default`/`absent`:
        // never silently overwrite the user's newer disabled choice, and allow explicit user-approved
        // keep-current retirement for ONLY this unambiguous verified state.
        if liveState == "disabled" && expectedExtension != nil && priorElection != "disabled" {
            return acceptDivergentDisabledElection ? .reconciled : .divergentDisabledElection
        }
        // Empty query for prior disabled election, unmatched copy, or ambiguous copies: keep pending.
        return .unresolved
    }

    /// Parses optional leading `+`/`-` election prefix and compares the full identifier token
    /// exactly so another identifier ending with the expected suffix (e.g. `other.<id>(1)`) or
    /// commentary/path substrings are never counted (H22-32).
    private static func matchesExpectedPluginIdentifier(_ line: Substring) -> Bool {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard !trimmed.isEmpty else { return false }
        let afterPrefix: Substring
        if let first = trimmed.first, first == "+" || first == "-" {
            afterPrefix = trimmed.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
        } else {
            afterPrefix = trimmed
        }
        guard !afterPrefix.isEmpty else { return false }
        let tokenEnd = afterPrefix.firstIndex(where: { $0 == "(" || $0 == " " || $0 == "\t" }) ?? afterPrefix.endIndex
        return afterPrefix[..<tokenEnd] == identifier[...]
    }

    /// Classifies the exact-path `pluginkit -m -A -D -v -i` election state for `expectedExtension`.
    /// When `expectedExtension` is nil (legacy ledger lacking `expectedExtensionPath`), refuses to
    /// pick a winner across mixed or multiple entries (returns `"ambiguous"`) (H12-15, H15-11).
    internal static func classifyPluginElection(_ output: String, expectedExtension: URL?) -> String {
        let entries = output.split(separator: "\n").filter { matchesExpectedPluginIdentifier($0) }
        guard !entries.isEmpty else { return "absent" }
        let matched: [Substring]
        if let expectedExtension {
            let expectedStd = expectedExtension.standardizedFileURL.path
            let expectedCanonical = expectedExtension.resolvingSymlinksInPath().standardizedFileURL.path
            matched = entries.filter { line in
                guard let rawPath = extractedPluginKitPath(from: line) else { return false }
                let candidateURL = URL(fileURLWithPath: rawPath)
                let candidateStd = candidateURL.standardizedFileURL.path
                let candidateCanonical = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
                return candidateStd == expectedStd || candidateCanonical == expectedCanonical
            }
            guard !matched.isEmpty else { return "unmatched" }
        } else {
            // Without an expected path (legacy ledger), multiple entries are ambiguous so we never
            // mutate an unrelated copy on another volume (H15-11).
            if entries.count > 1 { return "ambiguous" }
            matched = entries
        }
        let hasDisabled = matched.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("-") }
        let hasEnabled = matched.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("+") }
        let hasDefault = matched.contains {
            let trimmed = $0.trimmingCharacters(in: .whitespaces)
            return !trimmed.hasPrefix("+") && !trimmed.hasPrefix("-")
        }
        let distinctStates = (hasDisabled ? 1 : 0) + (hasEnabled ? 1 : 0) + (hasDefault ? 1 : 0)
        if distinctStates > 1 { return "ambiguous" }
        if hasDisabled { return "disabled" }
        if hasEnabled { return "enabled" }
        return "default"
    }

    private static func readTransactionState(at ledgerURL: URL, maxBytes: Int = maxLedgerBytes) -> String? {
        guard case .data(let data) = readBoundedLedgerFile(at: ledgerURL, maxBytes: maxBytes),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json["transactionState"] as? String
    }

    private static func readTransactionID(at ledgerURL: URL, maxBytes: Int = maxLedgerBytes) -> String? {
        guard case .data(let data) = readBoundedLedgerFile(at: ledgerURL, maxBytes: maxBytes),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json["transactionID"] as? String
    }

    private enum TransactionIDReadStatus: Equatable {
        case present(String)
        case absent
        case unreadable
    }

    private static func readTransactionIDStatus(at ledgerURL: URL, maxBytes: Int = maxLedgerBytes) -> TransactionIDReadStatus {
        switch readBoundedLedgerFile(at: ledgerURL, maxBytes: maxBytes) {
        case .missing:
            return .absent
        case .unreadable:
            return .unreadable
        case .data(let data):
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let txID = json["transactionID"] as? String,
                  !txID.isEmpty else {
                return .unreadable
            }
            return .present(txID)
        }
    }

    /// Reconciles a durable GUI Quick Look repair ledger left behind by an interrupted or force-quit
    /// repair. Serializes across threads and processes, skips committed records without replaying
    /// rollback, preserves distinct per-role viewer/editor handlers, reconciles displayOrder and
    /// userHasOrdered independently, classifies exact extension paths, and requires unambiguous
    /// post-action readback before retiring the ledger (H14-03, H15-01, H15-02, H15-09, H15-10, H15-11, H20-13, H22-20, H22-27).
    @discardableResult
    static func reconcileInterruptedGUILedger(
        at ledgerURL: URL? = nil,
        runner: Runner = run,
        currentEditorProvider: (String) -> String? = currentEditor,
        setEditorProvider: (String, String) -> OSStatus = setEditor,
        roleHandlersProvider: ((String) -> EditorRoleHandlers)? = nil,
        setRoleHandlerProvider: ((String, LSRolesMask, String) -> OSStatus)? = nil,
        orderSnapshotProvider: () -> OrderPreferencesSnapshot = { currentOrderPreferencesSnapshot() },
        expectedExtensionURL: URL? = nil,
        relocatedExtensionURL: URL? = nil,
        acceptDivergentDisabledElection: Bool = false,
        removeLedgerProvider: ((URL) throws -> Void)? = nil,
        transactionIDReaderForTesting: ((URL) throws -> String?)? = nil,
        transactionStateReaderForTesting: ((URL) -> String?)? = nil
    ) -> Bool {
        reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            runner: runner,
            currentEditorProvider: currentEditorProvider,
            setEditorProvider: setEditorProvider,
            roleHandlersProvider: roleHandlersProvider,
            setRoleHandlerProvider: setRoleHandlerProvider,
            orderSnapshotProvider: orderSnapshotProvider,
            expectedExtensionURL: expectedExtensionURL,
            relocatedExtensionURL: relocatedExtensionURL,
            acceptDivergentDisabledElection: acceptDivergentDisabledElection,
            removeLedgerProvider: removeLedgerProvider,
            transactionIDReaderForTesting: transactionIDReaderForTesting,
            transactionStateReaderForTesting: transactionStateReaderForTesting
        ) == .reconciled
    }

    static func reconcileInterruptedGUILedgerDetailed(
        at ledgerURL: URL? = nil,
        runner: Runner = run,
        currentEditorProvider: (String) -> String? = currentEditor,
        setEditorProvider: (String, String) -> OSStatus = setEditor,
        roleHandlersProvider: ((String) -> EditorRoleHandlers)? = nil,
        setRoleHandlerProvider: ((String, LSRolesMask, String) -> OSStatus)? = nil,
        orderSnapshotProvider: () -> OrderPreferencesSnapshot = { currentOrderPreferencesSnapshot() },
        expectedExtensionURL: URL? = nil,
        relocatedExtensionURL: URL? = nil,
        acceptDivergentDisabledElection: Bool = false,
        removeLedgerProvider: ((URL) throws -> Void)? = nil,
        transactionIDReaderForTesting: ((URL) throws -> String?)? = nil,
        transactionStateReaderForTesting: ((URL) -> String?)? = nil,
        savedHandlersProvider: (() -> [[String: Any]])? = nil
    ) -> StartupReconciliationOutcome {
        let targetURL = ledgerURL ?? resolvedDefaultGUILedgerURL()
        // Early no-work return ONLY when `lstat` confirms ENOENT (so a clean launch creates no
        // lock file, H16-08, while a dangling symlink, unreadable, or oversized file still enters
        // bounded inspection and reports unresolved, H22-27).
        guard ledgerPathNeedsInspection(at: targetURL) else {
            return .reconciled
        }
        switch withCoordinatedLedgerLock(for: targetURL, createParentDirectory: false, body: {
            reconcileInterruptedGUILedgerLocked(
                at: targetURL,
                runner: runner,
                currentEditorProvider: currentEditorProvider,
                setEditorProvider: setEditorProvider,
                roleHandlersProvider: roleHandlersProvider,
                setRoleHandlerProvider: setRoleHandlerProvider,
                orderSnapshotProvider: orderSnapshotProvider,
                expectedExtensionURL: expectedExtensionURL,
                relocatedExtensionURL: relocatedExtensionURL,
                acceptDivergentDisabledElection: acceptDivergentDisabledElection,
                removeLedgerProvider: removeLedgerProvider,
                transactionIDReaderForTesting: transactionIDReaderForTesting,
                transactionStateReaderForTesting: transactionStateReaderForTesting,
                savedHandlersProvider: savedHandlersProvider
            )
        }) {
        case .acquired(let outcome):
            return outcome
        case .lockBusy, .lockFailed:
            return .unresolved
        }
    }

    /// Startup convenience helper supplying real role-aware handlers and the current app's relocated
    /// extension path for app launch recovery (H15-02, H15-11, H29-13, H-15).
    @discardableResult
    static func reconcileStartupGUILedger(
        at ledgerURL: URL? = nil,
        appURL: URL = Bundle.main.bundleURL,
        acceptDivergentDisabledElection: Bool = false
    ) -> Bool {
        reconcileStartupGUILedgerDetailed(
            at: ledgerURL,
            appURL: appURL,
            acceptDivergentDisabledElection: acceptDivergentDisabledElection
        ) == .reconciled
    }

    static func reconcileStartupGUILedgerDetailed(
        at ledgerURL: URL? = nil,
        appURL: URL = Bundle.main.bundleURL,
        acceptDivergentDisabledElection: Bool = false
    ) -> StartupReconciliationOutcome {
        reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            roleHandlersProvider: { currentRoleHandlers($0) },
            setRoleHandlerProvider: { setRoleHandler($0, role: $1, $2) },
            relocatedExtensionURL: appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex"),
            acceptDivergentDisabledElection: acceptDivergentDisabledElection
        )
    }

    /// Validates an active schemaVersion == 2 ledger strictly before ANY system mutation occurs,
    /// requiring identity, state, all ownership/intent booleans (strict CFBoolean), election state,
    /// and dependent field consistency so incomplete/corrupted active v2 records remain untouched (H22-20, H22-25).
    private static func validateCompleteActiveV2Ledger(_ json: [String: Any]) -> Bool {
        guard let txID = json["transactionID"] as? String, !txID.isEmpty else { return false }
        guard let txState = json["transactionState"] as? String, txState == "active" else { return false }

        guard let editorsRestored = strictBool(json["editorsRestored"]),
              let hasPreDisplayOrder = strictBool(json["hasPreDisplayOrder"]),
              let hasPreUserHasOrdered = strictBool(json["hasPreUserHasOrdered"]),
              let wroteDisplayOrder = strictBool(json["wroteDisplayOrder"]),
              let displayOrderIntent = strictBool(json["displayOrderIntent"]),
              let wroteUserHasOrdered = strictBool(json["wroteUserHasOrdered"]),
              let userHasOrderedIntent = strictBool(json["userHasOrderedIntent"]),
              let wrotePluginElection = strictBool(json["wrotePluginElection"]) else {
            return false
        }

        let validRollbackStates: Set<String> = [
            "unknown", "pending", "committed", "retired", "retired-ledger-failed", "not-needed"
        ]
        guard let rollbackState = json["pluginElectionRollbackState"] as? String,
              validRollbackStates.contains(rollbackState) else {
            return false
        }

        let validPriorElections: Set<String> = [
            "unknown", "enabled", "disabled", "default", "absent", "unmatched", "ambiguous"
        ]
        if let rawPrior = json["priorPluginElection"] {
            guard let prior = rawPrior as? String, validPriorElections.contains(prior) else {
                return false
            }
        } else if wrotePluginElection || rollbackState == "pending" {
            return false
        }

        // Dependent consistency checks for pre-images and written payloads.
        let rawPreOrder = json["preDisplayOrder"]
        if hasPreDisplayOrder {
            guard rawPreOrder is [String] else { return false }
        } else if let rawPreOrder, !(rawPreOrder is NSNull) {
            return false
        }

        let rawPreFlag = json["preUserHasOrdered"]
        if hasPreUserHasOrdered {
            guard strictBool(rawPreFlag) != nil else { return false }
        } else if let rawPreFlag, !(rawPreFlag is NSNull) {
            return false
        }

        if wroteDisplayOrder || displayOrderIntent {
            guard let written = json["writtenDisplayOrder"] as? [String], !written.isEmpty else {
                return false
            }
        }

        // H26-21: Require strict boolean `writtenUserHasOrdered == true` whenever a schema-2
        // transaction owns or intends `userHasOrdered`, rejecting false/missing/non-boolean values.
        if wroteUserHasOrdered || userHasOrderedIntent {
            guard strictBool(json["writtenUserHasOrdered"]) == true else {
                return false
            }
        } else if let rawWrittenFlag = json["writtenUserHasOrdered"], !(rawWrittenFlag is NSNull) {
            guard strictBool(rawWrittenFlag) != nil else {
                return false
            }
        }

        if wrotePluginElection || rollbackState == "pending" {
            guard let prior = json["priorPluginElection"] as? String,
                  prior == "disabled" || prior == "default" || prior == "absent" else {
                return false
            }
            // H-17: Require a nonempty absolute `expectedExtensionPath` on schema-v2 pending
            // election rollback so a malformed/non-string path never falls back to pathless legacy matching!
            guard let extPath = json["expectedExtensionPath"] as? String,
                  !extPath.isEmpty,
                  extPath.hasPrefix("/") else {
                return false
            }
        }

        let hasPreRoles = json["preEditorRoles"] != nil && !(json["preEditorRoles"] is NSNull)
        let hasPreEditors = json["preEditors"] != nil && !(json["preEditors"] is NSNull)
        if hasPreRoles {
            guard let roles = json["preEditorRoles"] as? [String: [String: String]],
                  validEditorRoleMap(roles) else { return false }
        }
        if hasPreEditors {
            guard let editors = json["preEditors"] as? [String: String],
                  validEditorState(editors) else { return false }
        }
        if !editorsRestored {
            guard hasPreRoles || hasPreEditors else { return false }
        }

        return true
    }

    private static func reconcileInterruptedGUILedgerLocked(
        at targetURL: URL,
        runner: Runner,
        currentEditorProvider: (String) -> String?,
        setEditorProvider: (String, String) -> OSStatus,
        roleHandlersProvider: ((String) -> EditorRoleHandlers)?,
        setRoleHandlerProvider: ((String, LSRolesMask, String) -> OSStatus)?,
        orderSnapshotProvider: () -> OrderPreferencesSnapshot,
        expectedExtensionURL: URL?,
        relocatedExtensionURL: URL? = nil,
        acceptDivergentDisabledElection: Bool = false,
        removeLedgerProvider: ((URL) throws -> Void)? = nil,
        transactionIDReaderForTesting: ((URL) throws -> String?)? = nil,
        transactionStateReaderForTesting: ((URL) -> String?)? = nil,
        savedHandlersProvider: (() -> [[String: Any]])? = nil
    ) -> StartupReconciliationOutcome {
        let savedHandlers = (savedHandlersProvider ?? { savedEditorHandlers() })()
        let loadedLedger = loadAndClassifyRepairLedger(at: targetURL)
        guard case .classified(var json, let classification, let recoveredLegacyOversized) = loadedLedger else {
            if case .missing = loadedLedger {
                return .reconciled
            }
            return .unresolved
        }

        // H17-29, H22-20, H30-13, H35-14: Share the exact bounded legacy reader and schema/field
        // classifier with `--quicklook-diagnostics` so valid committed/active records are handled identically.
        let effectiveMaxBytes = recoveredLegacyOversized ? maxLegacyOversizedLedgerRecoveryBytes : maxLedgerBytes
        func inspectCurrentTxID() -> TransactionIDReadStatus {
            if let hook = transactionIDReaderForTesting {
                do {
                    if let value = try hook(targetURL), !value.isEmpty {
                        return .present(value)
                    }
                    return .unreadable
                } catch let err as NSError {
                    if (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoSuchFileError)
                        || (err.domain == NSPOSIXErrorDomain && err.code == Int(ENOENT)) {
                        return .absent
                    }
                    return .unreadable
                }
            }
            return readTransactionIDStatus(at: targetURL, maxBytes: effectiveMaxBytes)
        }
        let schemaVersion: Int?
        let expectedTxID: String?
        switch classification {
        case .unsupportedSchema, .invalid:
            return .unresolved
        case .committed(let ver, let txID):
            // H-16: Require verified matching transaction ownership (or verified absence) before
            // removing or reporting success on a committed record; if an external replacement or
            // read error is observed, leave the file untouched and report `.unresolved`.
            if ver == 2 {
                guard let txID else { return .unresolved }
                switch inspectCurrentTxID() {
                case .absent:
                    return .reconciled
                case .present(let currentID) where currentID == txID:
                    let remover = removeLedgerProvider ?? { try FileManager.default.removeItem(at: $0) }
                    try? remover(targetURL)
                    return .reconciled
                case .present, .unreadable:
                    return .unresolved
                }
            }
            if let txID {
                switch inspectCurrentTxID() {
                case .absent:
                    return .reconciled
                case .present(let currentID) where currentID == txID:
                    let remover = removeLedgerProvider ?? { try FileManager.default.removeItem(at: $0) }
                    try? remover(targetURL)
                    return .reconciled
                case .present, .unreadable:
                    return .unresolved
                }
            }
            let remover = removeLedgerProvider ?? { try FileManager.default.removeItem(at: $0) }
            try? remover(targetURL)
            return .reconciled
        case .active(let ver, let txID):
            schemaVersion = ver
            expectedTxID = txID
        }

        let appIdentifier = "com.xykong.Markdown"
        @inline(__always) func sameApp(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case let (a?, b?): return a.caseInsensitiveCompare(b) == .orderedSame
            case (nil, nil): return true
            default: return false
            }
        }
        @inline(__always) func isSelfApp(_ value: String?) -> Bool {
            value?.caseInsensitiveCompare(appIdentifier) == .orderedSame
        }

        var allReconciled = true
        var ledgerMutated = false

        // 1. Interrupted after `lsregister -f` before editor restore completed (H15-02, H15-11, H17-29, H19-17, H21-12, H22-25, H34-14):
        //    use strict CFBoolean validation so numeric 0/1 never passes as Bool. Also treat a
        //    legacy record that carries an editor baseline (`preEditors` or `preEditorRoles`) with
        //    NO usable `editorsRestored` flag as unresolved rather than discarding it as committed.
        let hasPresentPreRolesForFlagCheck = json["preEditorRoles"] != nil && !(json["preEditorRoles"] is NSNull)
        let hasPresentPreEditorsForFlagCheck = json["preEditors"] != nil && !(json["preEditors"] is NSNull)
        let hasNonEmptyOrMalformedEditorBaseline: Bool = {
            if hasPresentPreRolesForFlagCheck {
                guard let dict = json["preEditorRoles"] as? [String: [String: String]] else { return true }
                if !dict.isEmpty { return true }
            }
            if hasPresentPreEditorsForFlagCheck {
                guard let dict = json["preEditors"] as? [String: String] else { return true }
                if !dict.isEmpty { return true }
            }
            return false
        }()
        if let rawEditorsRestored = json["editorsRestored"], !(rawEditorsRestored is NSNull), strictBool(rawEditorsRestored) == nil {
            allReconciled = false
        } else if strictBool(json["editorsRestored"]) == nil && hasNonEmptyOrMalformedEditorBaseline {
            allReconciled = false
        } else if strictBool(json["editorsRestored"]) == false {
            var editorsAllOK = true
            let hasPreRoles = json["preEditorRoles"] != nil && !(json["preEditorRoles"] is NSNull)
            let hasPreEditors = json["preEditors"] != nil && !(json["preEditors"] is NSNull)
            let decodedRoles = json["preEditorRoles"] as? [String: [String: String]]
            let decodedLegacy = json["preEditors"] as? [String: String]

            if !hasPreRoles && !hasPreEditors {
                // H17-29: `editorsRestored == false` with BOTH baseline maps absent is incomplete.
                editorsAllOK = false
            } else if (hasPreRoles && decodedRoles == nil) || (hasPreEditors && decodedLegacy == nil) {
                // Present but malformed baseline map type.
                editorsAllOK = false
            } else {
                let roleUTIs: Set<String> = decodedRoles.map { Set($0.keys.filter { types.contains($0) }) } ?? []
                let legacyUTIs: Set<String> = decodedLegacy.map { Set($0.keys.filter { types.contains($0) }) } ?? []
                let coveredUTIs = roleUTIs.union(legacyUTIs)

                if coveredUTIs.isEmpty && !hasPreEditors {
                    // Empty `preEditorRoles` with no `preEditors` baseline cannot prove no UTI needed restoration
                    // if FluxMarkdown still owns a Markdown UTI (H19-17).
                    if types.contains(where: { isSelfApp(currentEditorProvider($0)) }) {
                        editorsAllOK = false
                    }
                } else {
                    for uti in coveredUTIs.sorted() {
                        if let roleDict = decodedRoles?[uti] {
                            let preAll = roleDict["all"]
                            let preViewer = roleDict["viewer"]
                            let preEditor = roleDict["editor"]
                            let hasAnyRoleValue = [preAll, preViewer, preEditor].contains { val in
                                if let val, !val.isEmpty { return true }
                                return false
                            }
                            if hasAnyRoleValue {
                                // #91: Self-heal active ledgers captured while FluxMarkdown.app was
                                // absent during a Homebrew upgrade, where LaunchServices reported
                                // `all == com.xykong.Markdown` alongside third-party fallback roles
                                // (e.g. Xcode/calibre) with no explicit non-self role preference.
                                if isAbsentAppSelfRoleFallback(
                                    for: uti,
                                    all: preAll,
                                    viewer: preViewer,
                                    editor: preEditor,
                                    handlers: savedHandlers
                                ), (decodedLegacy?[uti] == nil || isSelfApp(decodedLegacy?[uti])) {
                                    continue
                                }
                                if let roleHandlersProvider, let setRoleHandlerProvider {
                                    let roleOutcome = restoreSingleUTIRoles(
                                        uti: uti,
                                        targetAll: preAll,
                                        targetViewer: preViewer,
                                        targetEditor: preEditor,
                                        roleHandlersProvider: roleHandlersProvider,
                                        setRoleHandlerProvider: setRoleHandlerProvider,
                                        savedHandlers: savedHandlers
                                    )
                                    // Verify the final live role triple using positive observable handler lookups:
                                    // - For roles actually present before (`preViewer != nil` / `preEditor != nil`),
                                    //   a `nil` lookup means unobservable/unresolved so keep the ledger pending (H24-27, H25-19).
                                    // - For roles that were genuinely absent before (`nil`), an unchanged `nil` passes
                                    //   verification, and a role accepted as unassignable to `preAll` (#91/#92) passes,
                                    //   while an unreversed FluxMarkdown takeover still fails (H29-07)!
                                    let postLive = roleHandlersProvider(uti)
                                    let hasDistinctSaved = (preViewer != nil && preEditor != nil && !sameApp(preViewer, preEditor))
                                    let viewerAcceptedAbsent = roleOutcome.acceptedUnassignableAbsentRoles.contains(LSRolesMask.viewer.rawValue)
                                    let editorAcceptedAbsent = roleOutcome.acceptedUnassignableAbsentRoles.contains(LSRolesMask.editor.rawValue)
                                    let viewerUnsettled = (preViewer.map { !isSelfApp($0) } == true && (postLive.viewer == nil || isSelfApp(postLive.viewer)))
                                        || (preViewer == nil && !viewerAcceptedAbsent && preAll.map { !isSelfApp($0) } == true && isSelfApp(postLive.viewer))
                                    let editorUnsettled = (preEditor.map { !isSelfApp($0) } == true && (postLive.editor == nil || isSelfApp(postLive.editor)))
                                        || (preEditor == nil && !editorAcceptedAbsent && preAll.map { !isSelfApp($0) } == true && isSelfApp(postLive.editor))
                                    let observedAll = postLive.all ?? currentEditorProvider(uti)
                                    let allUnsettled = !hasDistinctSaved
                                        && preAll.map { !isSelfApp($0) } == true
                                        && (observedAll == nil || isSelfApp(observedAll))
                                    if !roleOutcome.errors.isEmpty || viewerUnsettled || editorUnsettled || allUnsettled {
                                        editorsAllOK = false
                                    }
                                } else if let preAll, !isSelfApp(preAll) {
                                    let hasDistinctSaved = (preViewer != nil && preEditor != nil && !sameApp(preViewer, preEditor))
                                        || (preViewer != nil && !sameApp(preViewer, preAll))
                                        || (preEditor != nil && !sameApp(preEditor, preAll))
                                    if hasDistinctSaved {
                                        // Cannot safely restore split roles without a role-specific setter (H15-02).
                                        editorsAllOK = false
                                    } else {
                                        let live = currentEditorProvider(uti)
                                        if live == nil {
                                            editorsAllOK = false
                                        } else if isSelfApp(live) {
                                            let st = setEditorProvider(uti, preAll)
                                            if st != noErr || !sameApp(currentEditorProvider(uti), preAll) {
                                                editorsAllOK = false
                                            }
                                        }
                                    }
                                }
                                continue
                            }
                            // Empty role dict for this UTI: fall through to unambiguous legacy `preEditors` if present,
                            // otherwise treat as incomplete whenever FluxMarkdown still owns the UTI (H19-17).
                        }

                        if let priorHandler = decodedLegacy?[uti], !priorHandler.isEmpty {
                            guard !isSelfApp(priorHandler) else { continue }
                            let flatLive = currentEditorProvider(uti)
                            if let roleHandlersProvider, let setRoleHandlerProvider {
                                let live = roleHandlersProvider(uti)
                                // R46 Host F-10: When all applicable roles and the flat handler are
                                // observable, agree with each other, and point to a non-FluxMarkdown
                                // third-party app, respect the user's later editor change and retire
                                // this schema-1 editor obligation without overwriting it.
                                let consistentThirdPartyAllRoles: Bool = {
                                    guard let liveAll = live.all,
                                          let liveViewer = live.viewer,
                                          let liveEditor = live.editor,
                                          let flatLive,
                                          !isSelfApp(liveAll),
                                          sameApp(liveAll, liveViewer),
                                          sameApp(liveAll, liveEditor),
                                          sameApp(liveAll, flatLive) else {
                                        return false
                                    }
                                    return true
                                }()
                                if consistentThirdPartyAllRoles {
                                    continue
                                }
                                let hasLiveSplit = (live.viewer != nil && live.editor != nil && !sameApp(live.viewer, live.editor))
                                    || (live.editor != nil && !isSelfApp(live.editor) && !sameApp(live.editor, priorHandler))
                                    || (live.viewer != nil && !isSelfApp(live.viewer) && !sameApp(live.viewer, priorHandler))
                                if hasLiveSplit {
                                    editorsAllOK = false
                                    continue
                                }
                                let observedPreAll = live.all ?? flatLive
                                let anyRolePointsToSelf = isSelfApp(observedPreAll) || isSelfApp(live.viewer) || isSelfApp(live.editor)
                                if observedPreAll == nil && live.viewer == nil && live.editor == nil {
                                    // Current handlers are completely unobservable: preserve ledger (H25-19).
                                    editorsAllOK = false
                                    continue
                                }
                                guard anyRolePointsToSelf else { continue }
                                // R60 H-F03: First invoke `setEditorProvider` (preserving flat `.all`
                                // caller compatibility), then inspect all roles via `roleHandlersProvider`
                                // and invoke `restoreSingleUTIRoles` via `setRoleHandlerProvider` whenever
                                // any individual role (`.all`, `.viewer`, or `.editor`) still points to
                                // FluxMarkdown or failed restoration; never retire while any role stays self.
                                let flatStatus = setEditorProvider(uti, priorHandler)
                                let midLive = roleHandlersProvider(uti)
                                let midAll = midLive.all ?? currentEditorProvider(uti)
                                let midStillSelf = isSelfApp(midAll) || isSelfApp(midLive.viewer) || isSelfApp(midLive.editor)
                                let midUnobservable = (midAll == nil && midLive.viewer == nil && midLive.editor == nil)
                                var roleErrors: [String] = []
                                if flatStatus != noErr || midStillSelf || midUnobservable {
                                    roleErrors = restoreSingleUTIRoles(
                                        uti: uti,
                                        targetAll: priorHandler,
                                        targetViewer: priorHandler,
                                        targetEditor: priorHandler,
                                        roleHandlersProvider: roleHandlersProvider,
                                        setRoleHandlerProvider: setRoleHandlerProvider
                                    ).errors
                                }
                                let postLive = roleHandlersProvider(uti)
                                let observedPostAll = postLive.all ?? currentEditorProvider(uti)
                                let stillSelf = isSelfApp(observedPostAll) || isSelfApp(postLive.viewer) || isSelfApp(postLive.editor)
                                let unobservable = (observedPostAll == nil && postLive.viewer == nil && postLive.editor == nil)
                                if !roleErrors.isEmpty || stillSelf || unobservable {
                                    editorsAllOK = false
                                }
                                continue
                            }
                            if let roleHandlersProvider {
                                let live = roleHandlersProvider(uti)
                                let consistentThirdPartyAllRoles: Bool = {
                                    guard let liveAll = live.all,
                                          let liveViewer = live.viewer,
                                          let liveEditor = live.editor,
                                          let flatLive,
                                          !isSelfApp(liveAll),
                                          sameApp(liveAll, liveViewer),
                                          sameApp(liveAll, liveEditor),
                                          sameApp(liveAll, flatLive) else {
                                        return false
                                    }
                                    return true
                                }()
                                if consistentThirdPartyAllRoles {
                                    continue
                                }
                                let hasLiveSplit = (live.viewer != nil && live.editor != nil && !sameApp(live.viewer, live.editor))
                                    || (live.editor != nil && !isSelfApp(live.editor) && !sameApp(live.editor, priorHandler))
                                    || (live.viewer != nil && !isSelfApp(live.viewer) && !sameApp(live.viewer, priorHandler))
                                if hasLiveSplit {
                                    editorsAllOK = false
                                    continue
                                }
                            }
                            if flatLive == nil {
                                // Current handler is unknown/unobservable: preserve the backup ledger (H25-19).
                                editorsAllOK = false
                                continue
                            }
                            guard isSelfApp(flatLive) else { continue }
                            let st = setEditorProvider(uti, priorHandler)
                            let postFlatOK = (st == noErr && sameApp(currentEditorProvider(uti), priorHandler))
                            if let roleHandlersProvider {
                                let postLive = roleHandlersProvider(uti)
                                if !postFlatOK || isSelfApp(postLive.viewer) || isSelfApp(postLive.editor) || isSelfApp(postLive.all) {
                                    editorsAllOK = false
                                }
                            } else if !postFlatOK {
                                editorsAllOK = false
                            }
                        } else if isSelfApp(currentEditorProvider(uti)) {
                            editorsAllOK = false
                        }
                    }
                }
            }
            if editorsAllOK {
                json["editorsRestored"] = true
                ledgerMutated = true
            } else {
                allReconciled = false
            }
        }

        // 2. Reconcile `userHasOrdered` and `displayOrder` INDEPENDENTLY against live, intended,
        //    and prior values on interrupted attempts, with readback verification (H15-09, H15-11, H17-29, H22-25).
        let preferences = "com.apple.preferences.extensions.QuickLook"
        let flagIntentBad = json["userHasOrderedIntent"] != nil && strictBool(json["userHasOrderedIntent"]) == nil
        let flagWroteBad = json["wroteUserHasOrdered"] != nil && strictBool(json["wroteUserHasOrdered"]) == nil
        let flagOwned = (strictBool(json["userHasOrderedIntent"]) == true) || (strictBool(json["wroteUserHasOrdered"]) == true)
        let rawWrittenUserHasOrdered = json["writtenUserHasOrdered"]
        let writtenFlagContradictory: Bool = {
            guard flagOwned else { return false }
            if schemaVersion == 2 {
                return strictBool(rawWrittenUserHasOrdered) != true
            }
            if let raw = rawWrittenUserHasOrdered, !(raw is NSNull) {
                return strictBool(raw) != true
            }
            return false
        }()
        if flagIntentBad || flagWroteBad || writtenFlagContradictory {
            allReconciled = false
        } else if flagOwned {
            guard let hasPreFlag = strictBool(json["hasPreUserHasOrdered"]) else {
                allReconciled = false
                // Missing required `hasPreUserHasOrdered` boolean prevents safe rollback.
                // Skip mutating Quick Look preferences.
                return .unresolved
            }
            let rawPreFlag = json["preUserHasOrdered"]
            // Reject contradictory presence bit + non-null prior value (B15-04).
            if !hasPreFlag && rawPreFlag != nil && !(rawPreFlag is NSNull) {
                allReconciled = false
            } else {
                let preFlag: Bool? = hasPreFlag ? strictBool(rawPreFlag) : nil
                if hasPreFlag && preFlag == nil {
                    allReconciled = false
                } else {
                    let liveFlag = orderSnapshotProvider().userHasOrdered
                    switch liveFlag {
                    case .unreadable:
                        allReconciled = false
                    case .valid(true):
                        if preFlag == true {
                            json["wroteUserHasOrdered"] = false
                            json["userHasOrderedIntent"] = false
                            ledgerMutated = true
                        } else {
                            let cmd: RegistrationCommandResult
                            if let prior = preFlag {
                                cmd = runner("/usr/bin/defaults", ["write", preferences, "userHasOrdered", "-bool", prior ? "true" : "false"])
                            } else {
                                cmd = runner("/usr/bin/defaults", ["delete", preferences, "userHasOrdered"])
                            }
                            let expected: SavedBoolState = preFlag.map { .valid($0) } ?? .absent
                            if cmd.status == 0 && orderSnapshotProvider().userHasOrdered == expected {
                                json["wroteUserHasOrdered"] = false
                                json["userHasOrderedIntent"] = false
                                ledgerMutated = true
                            } else {
                                allReconciled = false
                            }
                        }
                    case .valid(false), .absent:
                        json["wroteUserHasOrdered"] = false
                        json["userHasOrderedIntent"] = false
                        ledgerMutated = true
                    }
                }
            }
        }

        let orderIntentBad = json["displayOrderIntent"] != nil && strictBool(json["displayOrderIntent"]) == nil
        let orderWroteBad = json["wroteDisplayOrder"] != nil && strictBool(json["wroteDisplayOrder"]) == nil
        let orderOwned = (strictBool(json["displayOrderIntent"]) == true) || (strictBool(json["wroteDisplayOrder"]) == true)
        if orderIntentBad || orderWroteBad {
            allReconciled = false
        } else if orderOwned {
            guard let hasPreOrder = strictBool(json["hasPreDisplayOrder"]) else {
                allReconciled = false
                return .unresolved
            }
            let rawPreOrder = json["preDisplayOrder"]
            if !hasPreOrder && rawPreOrder != nil && !(rawPreOrder is NSNull) {
                allReconciled = false
            } else if let writtenOrder = json["writtenDisplayOrder"] as? [String] {
                let preOrder: [String]? = hasPreOrder ? (rawPreOrder as? [String]) : nil
                if hasPreOrder && preOrder == nil {
                    allReconciled = false
                } else {
                    let liveOrder = orderSnapshotProvider().displayOrder
                    switch liveOrder {
                    case .unreadable:
                        allReconciled = false
                    case .valid(let current) where current == writtenOrder:
                        let cmd: RegistrationCommandResult
                        if let prior = preOrder {
                            cmd = runner("/usr/bin/defaults", ["write", preferences, "displayOrder", "-array"] + prior)
                        } else {
                            cmd = runner("/usr/bin/defaults", ["delete", preferences, "displayOrder"])
                        }
                        let expected: SavedOrderState = preOrder.map { .valid($0) } ?? .absent
                        if cmd.status == 0 && orderSnapshotProvider().displayOrder == expected {
                            json["wroteDisplayOrder"] = false
                            json["displayOrderIntent"] = false
                            ledgerMutated = true
                        } else {
                            allReconciled = false
                        }
                    case .valid, .absent:
                        // Write never landed or user already changed `displayOrder`; preserve current choice.
                        json["wroteDisplayOrder"] = false
                        json["displayOrderIntent"] = false
                        ledgerMutated = true
                    }
                }
            } else {
                allReconciled = false
            }
        }

        // 3. Pending plugin election rollback from an interrupted run (H15-11, H16-07, H17-29, H22-25, H-15):
        //    validate required `priorPluginElection` and rollback state whenever election mutation is claimed.
        let nonElectionReconciled = allReconciled
        var divergentDisabledElectionOnly = false
        let electionWroteBad = json["wrotePluginElection"] != nil && strictBool(json["wrotePluginElection"]) == nil
        let wroteElection = (strictBool(json["wrotePluginElection"]) == true)
        let rollbackState = json["pluginElectionRollbackState"] as? String
        if electionWroteBad {
            allReconciled = false
        } else if wroteElection || rollbackState == "pending" {
            let terminalSafeStates: Set<String> = ["retired", "not-needed", "committed"]
            if !wroteElection && rollbackState != "pending" {
                // Unreachable branch, kept defensive.
            } else if wroteElection && rollbackState != nil && rollbackState != "pending" && !terminalSafeStates.contains(rollbackState!) {
                allReconciled = false
            } else if rollbackState == "pending" || (wroteElection && !terminalSafeStates.contains(rollbackState ?? "")) {
                if let priorElection = json["priorPluginElection"] as? String,
                   priorElection == "disabled" || priorElection == "default" || priorElection == "absent" {
                    let parsedExpectedExtURL: URL? = (json["expectedExtensionPath"] as? String)
                        .flatMap { (!$0.isEmpty && $0.hasPrefix("/")) ? URL(fileURLWithPath: $0) : nil }
                    let resolvedExtURL: URL? = expectedExtensionURL ?? parsedExpectedExtURL
                    // H-17: For schema v2+, never fall back to pathless legacy election matching
                    // when `expectedExtensionPath` is missing or malformed; keep pathless compatibility
                    // strictly isolated to legacy v1 ledgers.
                    if (schemaVersion ?? 1) >= 2 && resolvedExtURL == nil {
                        allReconciled = false
                    } else {
                        switch reconcilePluginElectionRollback(
                            priorElection: priorElection,
                            expectedExtension: resolvedExtURL,
                            relocatedExtension: relocatedExtensionURL,
                            acceptDivergentDisabledElection: acceptDivergentDisabledElection,
                            runner: runner
                        ) {
                        case .reconciled:
                            json["wrotePluginElection"] = false
                            json["pluginElectionRollbackState"] = "retired"
                            ledgerMutated = true
                        case .divergentDisabledElection:
                            allReconciled = false
                            divergentDisabledElectionOnly = nonElectionReconciled
                        case .unresolved:
                            allReconciled = false
                        }
                    }
                } else {
                    // H17-29: Missing or unrecognized `priorPluginElection` on an active pending rollback
                    // must remain unresolved rather than retiring/deleting the record.
                    allReconciled = false
                }
            }
        }

        // H16-09, H20-13, H-16: Require verified terminal state or verified absence before returning
        // success. Treat unreadable or changed transaction IDs on BOTH initial AND final reread as
        // unresolved while leaving any replacement record untouched (never calling `remover`!).
        if allReconciled {
            if let expectedTxID {
                switch inspectCurrentTxID() {
                case .absent:
                    return .reconciled
                case .unreadable:
                    return .unresolved
                case .present(let currentID) where currentID != expectedTxID:
                    // A different transaction now owns this path; preserve it untouched and do not claim ours retired.
                    return .unresolved
                case .present:
                    break
                }
            }
            json["transactionState"] = "committed"
            var terminalDurable = false
            if let terminalData = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
               (try? terminalData.write(to: targetURL, options: .atomic)) != nil {
                let observedState = transactionStateReaderForTesting != nil
                    ? transactionStateReaderForTesting!(targetURL)
                    : readTransactionState(at: targetURL, maxBytes: effectiveMaxBytes)
                let stateCommitted = (observedState == "committed")
                if let expectedTxID {
                    switch inspectCurrentTxID() {
                    case .absent:
                        return .reconciled
                    case .present(let currentID) where currentID == expectedTxID:
                        terminalDurable = stateCommitted
                    case .present, .unreadable:
                        // H-16: An external replacement or read failure occurred after writing;
                        // do NOT delete `targetURL` and do NOT report reconciliation succeeded!
                        return .unresolved
                    }
                } else {
                    terminalDurable = stateCommitted
                }
            } else if let expectedTxID {
                switch inspectCurrentTxID() {
                case .absent:
                    return .reconciled
                case .present(let currentID) where currentID == expectedTxID:
                    break
                case .present, .unreadable:
                    return .unresolved
                }
            } else {
                var st = stat()
                if lstat(targetURL.path, &st) != 0 && errno == ENOENT {
                    return .reconciled
                }
            }
            // R49 Host F-03: Never unlink a present ledger unless terminal `"committed"` state
            // was durably verified on disk; an unreadable or unverified state stays `.unresolved`
            // with the ledger preserved intact for the next recovery pass.
            guard terminalDurable else {
                return .unresolved
            }
            let remover = removeLedgerProvider ?? { try FileManager.default.removeItem(at: $0) }
            _ = try? remover(targetURL)
            return .reconciled
        } else if ledgerMutated {
            let canUpdate: Bool
            if let expectedTxID {
                canUpdate = (inspectCurrentTxID() == .present(expectedTxID))
            } else {
                canUpdate = true
            }
            if canUpdate,
               let updated = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
                try? updated.write(to: targetURL, options: .atomic)
            }
        }
        return divergentDisabledElectionOnly ? .divergentDisabledElection : .unresolved
    }

    /// Full Quick Look registration repair with per-role editor preservation, zero mutations on
    /// pre-registration signature failure, editor restoration BEFORE Quick Look preference writes,
    /// fresh pre-write read of `userHasOrdered`, positive readback on ambiguous `lsregister` exit,
    /// and readback-verified conditional rollback (H6-02..H9-02, H9-20..H9-22, B9-21, B9-22).
    /// R59 H-F09: Injectable monotonic clock for deterministic CLI repair budget testing.
    static var monotonicClockForTesting: (() -> TimeInterval)? = nil
    private static func currentMonotonicTime() -> TimeInterval {
        monotonicClockForTesting?() ?? ProcessInfo.processInfo.systemUptime
    }

    static func repair(
        appURL: URL,
        explicitEditors: [String: String]? = nil,
        explicitEditorRoles: [String: [String: String]]? = nil,
        captureEditors: () -> [String: String] = { editorState() },
        currentEditorProvider: (String) -> String? = currentEditor,
        setEditorProvider: (String, String) -> OSStatus = setEditor,
        orderSnapshotProvider: () -> OrderPreferencesSnapshot = { currentOrderPreferencesSnapshot() },
        runner: Runner = run,
        restore: (([String: String]) -> [String])? = nil,
        preserveConcurrentExplicitEditors: Bool = true,
        roleHandlersProvider: ((String) -> EditorRoleHandlers)? = nil,
        setRoleHandlerProvider: ((String, LSRolesMask, String) -> OSStatus)? = nil,
        verifyAmbiguousLSReadback: Bool = true,
        ledgerURL: URL? = nil,
        lockTimeoutSeconds: TimeInterval? = nil,
        deadlineUptime: TimeInterval? = nil,
        timedRunner: ((String, [String], TimeInterval) -> RegistrationCommandResult)? = nil,
        savedHandlersProvider: (() -> [[String: Any]])? = nil
    ) -> QuickLookRepairResult {
        var result = QuickLookRepairResult()
        let extensionURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let appIdentifier = "com.xykong.Markdown"
        if let explicitEditors, !validEditorState(explicitEditors) {
            result.errors.append("invalid-app-or-editor-state"); return result
        }
        if let explicitEditorRoles, !validEditorRoleMap(explicitEditorRoles) {
            result.errors.append("invalid-app-or-editor-state"); return result
        }
        guard appURL.isFileURL, appURL.pathExtension == "app",
              FileManager.default.fileExists(atPath: extensionURL.path) else {
            result.errors.append("invalid-app-or-editor-state"); return result
        }

        // R59 H-F09: Wrap subprocess execution with a monotonic budget when `deadlineUptime` is
        // supplied so every step respects remaining time and reserves headroom for cleanup, child
        // reap, ledger settlement, and localized CLI error output before any outer `_exit(124)`.
        func effectiveRunner(_ exe: String, _ args: [String]) -> RegistrationCommandResult {
            guard let deadlineUptime else {
                return runner(exe, args)
            }
            let remaining = deadlineUptime - currentMonotonicTime()
            guard remaining > 0.05 else {
                return RegistrationCommandResult(status: -15, output: "budget-exhausted")
            }
            let stepTimeout = min(15.0, remaining)
            if let timedRunner {
                return timedRunner(exe, args, stepTimeout)
            }
            return run(exe, args, timeout: stepTimeout, maxOutputBytes: defaultMaxOutputBytes, mergeStderr: true)
        }

        @inline(__always) func sameApp(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case let (a?, b?): return a.caseInsensitiveCompare(b) == .orderedSame
            case (nil, nil): return true
            default: return false
            }
        }
        @inline(__always) func isSelfApp(_ value: String?) -> Bool {
            value?.caseInsensitiveCompare(appIdentifier) == .orderedSame
        }

        // Step 1: Verify bundle signature BEFORE any LaunchServices/pluginkit/editor mutation.
        // Because `lsregister` has NOT run yet, return immediately without touching LaunchServices roles (H9-20).
        let sigCmd = effectiveRunner("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        if sigCmd.status != 0 {
            result.errors.append("signature:\(sigCmd.status)")
            return result
        }

        let defaultGUILedgerURL = resolvedDefaultGUILedgerURL()
        let effectiveLedgerPath: String
        let ownsDefaultGUILedger: Bool
        if let explicitLedgerURL = ledgerURL {
            // Explicit isolated ledger destination (e.g. unit tests) must NEVER inherit ambient
            // `FLUX_QL_CHANGE_LEDGER` from the surrounding environment (H17-46).
            effectiveLedgerPath = explicitLedgerURL.standardizedFileURL.path
            ownsDefaultGUILedger = true
        } else if let envLedgerPath = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"], !envLedgerPath.isEmpty {
            effectiveLedgerPath = envLedgerPath
            ownsDefaultGUILedger = false
        } else {
            // Always use the default app-owned journal when no external journal is specified,
            // even when CLI `--editor-state` was supplied (H17-08).
            effectiveLedgerPath = defaultGUILedgerURL.path
            ownsDefaultGUILedger = true
        }
        let lockedURL = URL(fileURLWithPath: effectiveLedgerPath)
        let effectiveLockTimeout: TimeInterval? = {
            guard let deadlineUptime else { return lockTimeoutSeconds }
            let remaining = max(0.05, deadlineUptime - currentMonotonicTime())
            if let explicit = lockTimeoutSeconds { return min(explicit, remaining) }
            return min(5.0, remaining)
        }()
        switch withCoordinatedLedgerLock(for: lockedURL, createParentDirectory: true, timeoutSeconds: effectiveLockTimeout, body: {
            executeLockedRepair(
                appURL: appURL,
                extensionURL: extensionURL,
                appIdentifier: appIdentifier,
                explicitEditors: explicitEditors,
                explicitEditorRoles: explicitEditorRoles,
                captureEditors: captureEditors,
                currentEditorProvider: currentEditorProvider,
                setEditorProvider: setEditorProvider,
                orderSnapshotProvider: orderSnapshotProvider,
                runner: effectiveRunner,
                restore: restore,
                preserveConcurrentExplicitEditors: preserveConcurrentExplicitEditors,
                roleHandlersProvider: roleHandlersProvider,
                setRoleHandlerProvider: setRoleHandlerProvider,
                verifyAmbiguousLSReadback: verifyAmbiguousLSReadback,
                defaultGUILedgerURL: defaultGUILedgerURL,
                effectiveLedgerPath: effectiveLedgerPath,
                ownsDefaultGUILedger: ownsDefaultGUILedger,
                initialResult: result,
                deadlineUptime: deadlineUptime,
                savedHandlersProvider: savedHandlersProvider
            )
        }) {
        case .lockBusy:
            result.errors.append("repair-ledger-lock-busy")
            return result
        case .lockFailed:
            result.errors.append("repair-ledger-lock-failed")
            return result
        case .acquired(let repairOutcome):
            return repairOutcome
        }
    }

    private static func executeLockedRepair(
        appURL: URL,
        extensionURL: URL,
        appIdentifier: String,
        explicitEditors: [String: String]?,
        explicitEditorRoles: [String: [String: String]]? = nil,
        captureEditors: () -> [String: String],
        currentEditorProvider: (String) -> String?,
        setEditorProvider: (String, String) -> OSStatus,
        orderSnapshotProvider: () -> OrderPreferencesSnapshot,
        runner: Runner,
        restore: (([String: String]) -> [String])?,
        preserveConcurrentExplicitEditors: Bool,
        roleHandlersProvider: ((String) -> EditorRoleHandlers)?,
        setRoleHandlerProvider: ((String, LSRolesMask, String) -> OSStatus)?,
        verifyAmbiguousLSReadback: Bool,
        defaultGUILedgerURL: URL,
        effectiveLedgerPath: String?,
        ownsDefaultGUILedger: Bool,
        initialResult: QuickLookRepairResult,
        deadlineUptime: TimeInterval? = nil,
        savedHandlersProvider: (() -> [[String: Any]])? = nil
    ) -> QuickLookRepairResult {
        var result = initialResult
        let savedHandlers = (savedHandlersProvider ?? { savedEditorHandlers() })()
        @inline(__always) func sameApp(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case let (a?, b?): return a.caseInsensitiveCompare(b) == .orderedSame
            case (nil, nil): return true
            default: return false
            }
        }
        @inline(__always) func isSelfApp(_ value: String?) -> Bool {
            value?.caseInsensitiveCompare(appIdentifier) == .orderedSame
        }

        // Step 2 (inside global lock): ALWAYS inspect and reconcile any prior unresolved default
        // app-owned ledger BEFORE capturing baselines or mutating shared Quick Look settings,
        // regardless of whether this invocation writes `FLUX_QL_CHANGE_LEDGER` (installer) or the
        // default ledger, so an abandoned app repair can never later replay rollback over a newer
        // installer repair (H15-10, H16-05, H22-26).
        var ledgersToReconcile: [URL] = []
        if ledgerPathNeedsInspection(at: defaultGUILedgerURL) {
            ledgersToReconcile.append(defaultGUILedgerURL)
        }
        if ownsDefaultGUILedger, let effectiveLedgerPath {
            let effectiveURL = URL(fileURLWithPath: effectiveLedgerPath).standardizedFileURL
            if effectiveURL.path != defaultGUILedgerURL.standardizedFileURL.path,
               ledgerPathNeedsInspection(at: effectiveURL) {
                ledgersToReconcile.append(effectiveURL)
            }
        }
        for existingURL in ledgersToReconcile {
            let outcome = reconcileInterruptedGUILedgerLocked(
                at: existingURL,
                runner: runner,
                currentEditorProvider: currentEditorProvider,
                setEditorProvider: setEditorProvider,
                roleHandlersProvider: roleHandlersProvider,
                setRoleHandlerProvider: setRoleHandlerProvider,
                orderSnapshotProvider: orderSnapshotProvider,
                expectedExtensionURL: nil,
                relocatedExtensionURL: extensionURL,
                savedHandlersProvider: savedHandlersProvider
            )
            switch outcome {
            case .reconciled:
                continue
            case .divergentDisabledElection:
                result.errors.append("repair-startup-recovery-divergent-election")
                return result
            case .unresolved:
                result.errors.append("repair-startup-recovery-unresolved")
                return result
            }
        }

        // Capture live editors (and optional role-specific viewer/editor handlers) INSIDE the lock
        // AFTER prior reconciliation completes so the new ledger, restoration, and verification
        // always see the restored choice (H8-10, H9-02, H13-19, H16-05).
        var preRegisterRoles: [String: EditorRoleHandlers] = [:]
        let preRegisterBaseline: [String: String]
        if let roleHandlersProvider {
            let legacyCaptured = (explicitEditors != nil) ? captureEditors() : [:]
            var coherentBaseline = legacyCaptured
            for type in types {
                let rawRoles = roleHandlersProvider(type)
                // #91: While FluxMarkdown.app is absent during `brew upgrade`, LaunchServices can
                // report `all == com.xykong.Markdown` alongside unrelated fallback apps for
                // `.viewer`/`.editor` (e.g. Xcode / calibre). Unless `LSHandlers` records an
                // explicit non-self specific role preference, normalize these absent-app fallbacks
                // back to FluxMarkdown so repair does not treat them as a deliberate split choice.
                let explicitAllowsSelfNormalization: Bool = {
                    if let savedFlat = explicitEditors?[type], !isSelfApp(savedFlat) {
                        return false
                    }
                    if let savedRoleMap = explicitEditorRoles?[type] {
                        return savedRoleMap.values.allSatisfy { isSelfApp($0) }
                    }
                    return true
                }()
                let roles: EditorRoleHandlers
                if explicitAllowsSelfNormalization,
                   isAbsentAppSelfRoleFallback(
                    for: type,
                    all: rawRoles.all,
                    viewer: rawRoles.viewer,
                    editor: rawRoles.editor,
                    handlers: savedHandlers
                ) {
                    roles = EditorRoleHandlers(all: appIdentifier, viewer: appIdentifier, editor: appIdentifier)
                } else {
                    roles = rawRoles
                }
                preRegisterRoles[type] = roles
                if explicitEditors == nil {
                    if let latest = roles.all ?? roles.editor ?? roles.viewer {
                        coherentBaseline[type] = latest
                    }
                } else if coherentBaseline[type] == nil, let latest = roles.all ?? roles.editor ?? roles.viewer {
                    coherentBaseline[type] = latest
                }
            }
            preRegisterBaseline = coherentBaseline
        } else {
            preRegisterBaseline = captureEditors()
        }

        let transactionID = UUID().uuidString
        var transactionState = "active"
        var priorPluginElection: String = "unknown"
        var ledgerPluginElectionWritten = false
        /// Explicitly distinguishes `"unknown"` (unreadable / never verified), `"pending"` (enabled from disabled,
        /// rollback still required on failure), `"committed"` (app-owned repair verified complete), `"retired"` (verified restored or never needed), and `"not-needed"` (H11-28, H15-01).
        var pluginElectionRollbackState: String = "unknown"
        var ledgerPriorOrder: [String]? = nil
        var ledgerPriorFlag: Bool? = nil
        var ledgerTargetOrder: [String] = []
        var ledgerOrderWritten = false
        var ledgerOrderIntent = false
        var ledgerOrderObservedComplete = false
        var ledgerFlagWritten = false
        var ledgerFlagIntent = false
        var ledgerFlagObservedComplete = false
        var ledgerEditorsRestored = false

        // Compute ONE unified effective role triple `(all, viewer, editor)` BEFORE persisting the
        // pre-registration baseline ledger and reuse it across restoration, verification, and
        // crash recovery so interrupted repair and uninterrupted repair always converge identically (H17-08, H18-08, R41 F-06).
        func hasDistinctLivePreSplit(for uti: String) -> Bool {
            // #91: If persisted LSHandlers still unambiguously assign `.all` to FluxMarkdown (no
            // conflicting non-self specific roles), differing live role fallbacks observed while
            // the app is unregistered (e.g. `editor=Xcode, viewer=calibre`) are absent-app
            // fallbacks across the upgrade gap rather than a deliberate user split choice.
            if hasUnambiguousSavedSelfPreference(for: uti, handlers: savedHandlers) {
                return false
            }
            guard let r = preRegisterRoles[uti] else { return false }
            let distinct = Set([r.all, r.viewer, r.editor].compactMap { $0?.lowercased() })
            return distinct.count > 1
        }
        func savedSelectionIsUnambiguousSelf(for uti: String, savedEditor: String) -> Bool {
            if let explicitRoles = explicitEditorRoles?[uti] {
                return isSelfApp(explicitRoles["all"])
                    && isSelfApp(explicitRoles["viewer"])
                    && isSelfApp(explicitRoles["editor"])
            }
            return isSelfApp(savedEditor)
        }
        var explicitSelfTypes: Set<String> = []
        var effectiveLedgerEditors = preRegisterBaseline
        if let explicitEditors {
            if preserveConcurrentExplicitEditors {
                for (type, savedEditor) in explicitEditors {
                    if savedSelectionIsUnambiguousSelf(for: type, savedEditor: savedEditor) && !hasDistinctLivePreSplit(for: type) {
                        explicitSelfTypes.insert(type)
                        effectiveLedgerEditors[type] = appIdentifier
                    } else if let preReg = preRegisterBaseline[type],
                              !isSelfApp(preReg),
                              !sameApp(preReg, savedEditor) {
                        effectiveLedgerEditors[type] = preReg
                    } else {
                        effectiveLedgerEditors[type] = savedEditor
                    }
                }
            } else {
                for (type, savedEditor) in explicitEditors {
                    effectiveLedgerEditors[type] = savedEditor
                }
            }
        }

        func computeUnifiedRoleTargets(for uti: String, targets: [String: String]) -> EditorRoleHandlers {
            // R41 F-06: Honor an explicit all-three-self snapshot BEFORE resolving per-role
            // fallbacks so a temporary upgrade-gap fallback B never overrides FluxMarkdown when
            // live roles have not split.
            if explicitSelfTypes.contains(uti) {
                return EditorRoleHandlers(all: appIdentifier, viewer: appIdentifier, editor: appIdentifier)
            }
            if let explicitRoles = explicitEditorRoles?[uti] {
                let pre = preRegisterRoles[uti]
                let savedAll = explicitRoles["all"]
                func resolveRole(saved: String?, live: String?, fallbackAll: String?) -> String? {
                    if preserveConcurrentExplicitEditors, let live, !isSelfApp(live), !sameApp(live, saved) {
                        return live
                    }
                    if let saved {
                        return saved
                    }
                    // R42 Host F-04: When a sparse `role-handlers` snapshot supplies an external
                    // `all` default and omits `viewer`/`editor`, apply `all` whenever live is nil
                    // or FluxMarkdown while still preserving explicit self choices and distinct
                    // live third-party handlers.
                    if let fallbackAll, !isSelfApp(fallbackAll), (live == nil || isSelfApp(live)) {
                        return fallbackAll
                    }
                    return live
                }
                return EditorRoleHandlers(
                    all: resolveRole(saved: savedAll, live: pre?.all, fallbackAll: nil),
                    viewer: resolveRole(saved: explicitRoles["viewer"], live: pre?.viewer, fallbackAll: savedAll),
                    editor: resolveRole(saved: explicitRoles["editor"], live: pre?.editor, fallbackAll: savedAll)
                )
            }
            let pre = preRegisterRoles[uti] ?? EditorRoleHandlers(all: targets[uti], viewer: nil, editor: nil)
            let hasExplicitUpgradeSnapshot = (explicitEditors != nil)
            // For ordinary GUI repair (`explicitEditors == nil`), prefer the latest coherent `pre.all`
            // snapshot over any earlier baseline dictionary so `.all` agrees with viewer/editor (H13-19).
            let targetAll = hasExplicitUpgradeSnapshot ? (targets[uti] ?? pre.all) : (pre.all ?? targets[uti])
            // For ordinary GUI repairs (`explicitEditors == nil`), preserve EVERY pre-registration
            // per-role handler verbatim—including a deliberate self viewer in a split triple (H11-27).
            // Only substitute `targetAll` over a self role during an explicit upgrade snapshot without
            // a distinct split role choice (H10-27).
            let hasPreSplitChoice = (pre.viewer != nil && pre.editor != nil && !sameApp(pre.viewer, pre.editor))
            // H29-07: Preserve genuinely absent `.viewer`/`.editor` roles as `nil` instead of
            // fabricating `targetAll` into `preEditorRoles` and verification baselines.
            // `restoreSingleUTIRoles` already falls back to `targetAll` ONLY when reversing an
            // actual FluxMarkdown takeover, while an unchanged absent role passes verification!
            let targetViewer: String?
            if let v = pre.viewer {
                if isSelfApp(v) && hasExplicitUpgradeSnapshot && !hasPreSplitChoice {
                    targetViewer = targetAll
                } else {
                    targetViewer = v
                }
            } else {
                targetViewer = nil
            }
            let targetEditor: String?
            if let e = pre.editor {
                if isSelfApp(e) && hasExplicitUpgradeSnapshot && !hasPreSplitChoice {
                    targetEditor = targetAll
                } else {
                    targetEditor = e
                }
            } else {
                targetEditor = nil
            }
            return EditorRoleHandlers(all: targetAll, viewer: targetViewer, editor: targetEditor)
        }

        var serializedPreEditorRoles: [String: [String: String]] = [:]
        for uti in types where preRegisterRoles[uti] != nil || explicitSelfTypes.contains(uti) || explicitEditorRoles?[uti] != nil {
            let unified = computeUnifiedRoleTargets(for: uti, targets: effectiveLedgerEditors)
            var dict: [String: String] = [:]
            if let a = unified.all { dict["all"] = a }
            if let v = unified.viewer { dict["viewer"] = v }
            if let e = unified.editor { dict["editor"] = e }
            if !dict.isEmpty { serializedPreEditorRoles[uti] = dict }
        }

        func serializedUnifiedChangeLedgerData(
            txState: String = transactionState,
            orderWritten: Bool = ledgerOrderWritten,
            orderIntent: Bool = ledgerOrderIntent,
            orderObservedComplete: Bool = ledgerOrderObservedComplete,
            flagWritten: Bool = ledgerFlagWritten,
            flagIntent: Bool = ledgerFlagIntent,
            flagObservedComplete: Bool = ledgerFlagObservedComplete,
            priorOrder: [String]? = ledgerPriorOrder,
            targetOrder: [String] = ledgerTargetOrder,
            priorFlag: Bool? = ledgerPriorFlag,
            pluginElectionWritten: Bool = ledgerPluginElectionWritten,
            rollbackState: String = pluginElectionRollbackState
        ) -> Data? {
            var payload: [String: Any] = [
                "schemaVersion": 2,
                "transactionID": transactionID,
                "transactionState": txState,
                "expectedExtensionPath": extensionURL.path,
                "editorsRestored": ledgerEditorsRestored,
                "preEditors": effectiveLedgerEditors,
                "hasPreDisplayOrder": priorOrder != nil,
                "hasPreUserHasOrdered": priorFlag != nil,
                "wroteDisplayOrder": orderWritten,
                "displayOrderIntent": orderIntent,
                "displayOrderObservedComplete": orderObservedComplete,
                "wroteUserHasOrdered": flagWritten,
                "userHasOrderedIntent": flagIntent,
                "userHasOrderedObservedComplete": flagObservedComplete,
                "priorPluginElection": priorPluginElection,
                "wrotePluginElection": pluginElectionWritten,
                "pluginElectionRollbackState": rollbackState,
            ]
            if !serializedPreEditorRoles.isEmpty {
                payload["preEditorRoles"] = serializedPreEditorRoles
            }
            if let priorOrder { payload["preDisplayOrder"] = priorOrder }
            if let priorFlag { payload["preUserHasOrdered"] = priorFlag }
            if orderWritten || orderIntent { payload["writtenDisplayOrder"] = targetOrder }
            if flagWritten || flagIntent { payload["writtenUserHasOrdered"] = true }
            // F-04: Validate active schema-v2 ledger payloads against the startup reader's exact
            // schema & identifier rules BEFORE persisting so repair never writes an active rollback
            // ledger that startup recovery will classify as invalid and refuse!
            if txState == "active" {
                guard validateCompleteActiveV2Ledger(payload) else {
                    return nil
                }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
                  data.count <= Self.maxLedgerBytes else {
                return nil
            }
            return data
        }

        func writeUnifiedChangeLedger() -> Bool {
            guard let effectiveLedgerPath, !effectiveLedgerPath.isEmpty else { return true }
            let targetURL = URL(fileURLWithPath: effectiveLedgerPath)
            // H23-16: Enforce `maxLedgerBytes` BEFORE writing or replacing the last readable
            // record so repair can never publish an unreadable oversized ledger!
            guard let data = serializedUnifiedChangeLedgerData() else {
                return false
            }
            if ownsDefaultGUILedger {
                do {
                    try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                } catch {
                    return false
                }
            }
            return (try? data.write(to: targetURL, options: .atomic)) != nil
        }

        // F-04: Validate the assembled editor and split-role maps against the active-ledger
        // reader's strict identifier grammar BEFORE writing a rollback ledger or invoking
        // `lsregister -f`, surfacing an actionable failure with zero system mutations.
        guard validEditorState(effectiveLedgerEditors) && validEditorRoleMap(serializedPreEditorRoles) else {
            result.errors.append("repair-baseline-unrepresentable")
            return result
        }

        // R59 H-F09: Do not start a mutating `lsregister` step if there is insufficient remaining
        // budget to run it AND verify/restore editors before the CLI deadline expires.
        if let deadlineUptime, (deadlineUptime - currentMonotonicTime()) < 4.0 {
            result.errors.append("launchservices:-15")
            return result
        }

        // B05: ALWAYS persist the pre-registration editor baseline & intent BEFORE `lsregister -f`
        // (for BOTH default GUI ledgers AND installer-owned `FLUX_QL_CHANGE_LEDGER` paths) so an
        // interruption between `lsregister -f` and native editor restore always leaves durable role
        // handlers and fails closed if the ledger cannot be written (H14-03, H15-08, B05).
        if let effectiveLedgerPath, !effectiveLedgerPath.isEmpty {
            guard writeUnifiedChangeLedger() else {
                result.errors.append("repair-baseline-ledger-failed")
                return result
            }
        }

        let lsCmd = runner(
            "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
            ["-f", appURL.path]
        )
        var hadAmbiguousLSWarning = false
        if lsCmd.status != 0 {
            if isBenignSpotlightScanWarning(lsCmd) {
                hadAmbiguousLSWarning = true
                result.warnings.append("launchservices-spotlight-scan")
            } else {
                result.errors.append("launchservices:\(lsCmd.status)")
            }
        }

        // Helper performing conditional restoration per role so `.all` restoration NEVER overwrites a
        // distinct `.editor` or `.viewer` handler (H9-02), concurrent third-party switches are preserved (H7-02, H10-25),
        // explicit self selections are never replaced by a temporary upgrade-gap fallback (H10-24), and
        // effective per-role targets are retained for honest post-registration verification (H10-27).
        var wroteHandlersByType: [String: Set<String>] = [:]
        var effectiveVerificationRoles: [String: EditorRoleHandlers] = [:]
        var acceptedAbsentRolesByType: [String: Set<UInt32>] = [:]

        func resolvedRoleTargets(for type: String, targets: [String: String]) -> EditorRoleHandlers {
            computeUnifiedRoleTargets(for: type, targets: targets)
        }

        func performConditionalAllRestore(_ targets: [String: String], subsetOnly: Bool = false) -> [String] {
            if !subsetOnly {
                for type in types {
                    let targetAll = explicitSelfTypes.contains(type) ? appIdentifier : (targets[type] ?? preRegisterBaseline[type])
                    effectiveVerificationRoles[type] = EditorRoleHandlers(all: targetAll, viewer: nil, editor: nil)
                }
            }
            guard !targets.isEmpty else { return [] }
            if let restore {
                var stillHijacked: [String: String] = [:]
                for (type, prior) in targets {
                    guard !isSelfApp(prior) else { continue }
                    if isSelfApp(currentEditorProvider(type)) {
                        stillHijacked[type] = prior
                    }
                }
                return stillHijacked.isEmpty ? [] : restore(stillHijacked)
            }
            return restoreEditors(
                targets,
                expectedCurrent: appIdentifier,
                current: currentEditorProvider,
                set: setEditorProvider
            )
        }

        func performRoleAwareRestore(targets: [String: String], subsetOnly: Bool = false) -> [String] {
            guard let roleHandlersProvider else {
                return performConditionalAllRestore(targets, subsetOnly: subsetOnly)
            }
            let targetTypes = subsetOnly ? types.filter { targets[$0] != nil } : types
            guard let setRoleHandlerProvider else {
                // Without an injected role setter (e.g. unit tests mocking `roleHandlersProvider`),
                // NEVER call the real system LaunchServices setter; only restore `.all` when no
                // distinct roles would be clobbered, otherwise let verification report unconfirmed.
                var errors: [String] = []
                for type in targetTypes {
                    let effective: EditorRoleHandlers
                    if subsetOnly, let frozen = effectiveVerificationRoles[type] {
                        effective = frozen
                    } else {
                        effective = resolvedRoleTargets(for: type, targets: targets)
                        if !subsetOnly {
                            effectiveVerificationRoles[type] = effective
                        }
                    }
                    let targetAll = effective.all
                    let targetViewer = effective.viewer
                    let targetEditor = effective.editor
                    let live = roleHandlersProvider(type)
                    let hasDistinctRoles: Bool = {
                        if let v = targetViewer, let e = targetEditor, !sameApp(v, e) { return true }
                        if let a = targetAll, let v = targetViewer, !sameApp(v, a) { return true }
                        if let a = targetAll, let e = targetEditor, !sameApp(e, a) { return true }
                        if let liveE = live.editor, !isSelfApp(liveE), let a = targetAll, !sameApp(liveE, a) { return true }
                        if let liveV = live.viewer, !isSelfApp(liveV), let a = targetAll, !sameApp(liveV, a) { return true }
                        return false
                    }()
                    if !hasDistinctRoles,
                       let priorAll = targetAll, !isSelfApp(priorAll),
                       isSelfApp(live.all) {
                        let st = setEditorProvider(type, priorAll)
                        wroteHandlersByType[type, default: []].insert(priorAll.lowercased())
                        if st != noErr {
                            errors.append("editor-restore:\(st)")
                        }
                    }
                }
                return errors
            }
            var errors: [String] = []
            for type in targetTypes {
                let effective: EditorRoleHandlers
                if subsetOnly, let frozen = effectiveVerificationRoles[type] {
                    effective = frozen
                } else {
                    effective = resolvedRoleTargets(for: type, targets: targets)
                    if !subsetOnly {
                        effectiveVerificationRoles[type] = effective
                    }
                }
                let roleOutcome = restoreSingleUTIRoles(
                    uti: type,
                    targetAll: effective.all,
                    targetViewer: effective.viewer,
                    targetEditor: effective.editor,
                    roleHandlersProvider: roleHandlersProvider,
                    setRoleHandlerProvider: setRoleHandlerProvider,
                    savedHandlers: savedHandlers,
                    onHandlerWritten: { written in
                        wroteHandlersByType[type, default: []].insert(written.lowercased())
                    }
                )
                errors += roleOutcome.errors
                if !roleOutcome.acceptedUnassignableAbsentRoles.isEmpty {
                    acceptedAbsentRolesByType[type, default: []].formUnion(roleOutcome.acceptedUnassignableAbsentRoles)
                }
            }
            return errors
        }

        // Complete conditional editor restoration IMMEDIATELY after `lsregister` and BEFORE starting
        // Quick Look preference writes so an editor-restore failure never leaves displayOrder /
        // userHasOrdered modified behind a fatal error (H9-21).
        if let explicitEditors {
            if preserveConcurrentExplicitEditors {
                var effectiveTargets: [String: String] = [:]
                for (type, preReg) in preRegisterBaseline where !isSelfApp(preReg) {
                    effectiveTargets[type] = preReg
                }
                for (type, savedEditor) in explicitEditors {
                    if savedSelectionIsUnambiguousSelf(for: type, savedEditor: savedEditor) && !hasDistinctLivePreSplit(for: type) {
                        // Preserve unambiguous explicit-self selection across the uninstall/upgrade
                        // gap instead of writing a temporary LaunchServices fallback handler back (H10-24, R41 F-06, #91).
                        explicitSelfTypes.insert(type)
                        effectiveTargets[type] = appIdentifier
                    } else if let preReg = preRegisterBaseline[type],
                              !isSelfApp(preReg),
                              !sameApp(preReg, savedEditor) {
                        effectiveTargets[type] = preReg
                    } else {
                        effectiveTargets[type] = savedEditor
                    }
                }
                result.errors += performRoleAwareRestore(targets: effectiveTargets)
            } else if let restore {
                for type in types {
                    let t = explicitEditors[type] ?? preRegisterBaseline[type]
                    effectiveVerificationRoles[type] = EditorRoleHandlers(all: t, viewer: t, editor: t)
                }
                result.errors += restore(explicitEditors)
            } else {
                for type in types {
                    let t = explicitEditors[type] ?? preRegisterBaseline[type]
                    effectiveVerificationRoles[type] = EditorRoleHandlers(all: t, viewer: t, editor: t)
                }
                result.errors += restoreEditors(explicitEditors, current: currentEditorProvider, set: setEditorProvider)
            }
        } else {
            var hijackedToRestore: [String: String] = [:]
            for (type, priorEditor) in preRegisterBaseline where !isSelfApp(priorEditor) {
                if roleHandlersProvider != nil || isSelfApp(currentEditorProvider(type)) {
                    hijackedToRestore[type] = priorEditor
                }
            }
            result.errors += performRoleAwareRestore(targets: hijackedToRestore)
        }
        // Keep `ledgerEditorsRestored` provisional (`false`) until the final post-registration role
        // verification confirms no delayed LaunchServices/PluginKit self-takeover occurred (H22-05).
        ledgerEditorsRestored = false
        if ownsDefaultGUILedger {
            _ = writeUnifiedChangeLedger()
        }

        func parsePluginElection(_ output: String) -> String {
            classifyPluginElection(output, expectedExtension: extensionURL)
        }

        if result.errors.isEmpty {
            let addCmd = runner("/usr/bin/pluginkit", ["-a", extensionURL.path])
            if addCmd.status != 0 {
                result.errors.append("extension-add:\(addCmd.status)")
            } else {
                // Require a reliable, complete pre-election read BEFORE changing election so a
                // timed-out, truncated, or unreadable query never mutates election (H11-28, H22-21).
                var priorCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
                if priorCmd.status == 0 && priorCmd.isOutputComplete {
                    priorPluginElection = parsePluginElection(priorCmd.output)
                    if priorPluginElection == "absent" {
                        for _ in 0..<2 {
                            let retryCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
                            priorCmd = retryCmd
                            guard retryCmd.status == 0 && retryCmd.isOutputComplete else { break }
                            priorPluginElection = parsePluginElection(retryCmd.output)
                            if priorPluginElection != "absent" { break }
                        }
                    }
                }
                if priorCmd.status != 0 || !priorCmd.isOutputComplete {
                    priorPluginElection = "unknown"
                    pluginElectionRollbackState = "unknown"
                    let codeSuffix = priorCmd.isOutputComplete ? "\(priorCmd.status)" : "incomplete"
                    result.errors.append("extension-election-read:\(codeSuffix)")
                } else {
                    if priorPluginElection == "unmatched" || priorPluginElection == "ambiguous" {
                        // Refuse to mutate election when pluginkit returned unrelated or conflicting records (H12-15).
                        pluginElectionRollbackState = "unknown"
                        result.errors.append("extension-election-read:\(priorPluginElection)")
                    } else {
                        var intentOK = true
                        if priorPluginElection == "disabled" || priorPluginElection == "default" || priorPluginElection == "absent" {
                            ledgerPluginElectionWritten = true
                            pluginElectionRollbackState = "pending"
                            if !writeUnifiedChangeLedger() {
                                ledgerPluginElectionWritten = false
                                pluginElectionRollbackState = "unknown"
                                result.errors.append("extension-election-ledger-failed")
                                intentOK = false
                            }
                        } else {
                            pluginElectionRollbackState = "not-needed"
                            _ = writeUnifiedChangeLedger()
                        }
                        if intentOK {
                            // R59 H-F09: Require enough remaining monotonic budget to both run
                            // `pluginkit -e use` and perform post-enable readback verification;
                            // otherwise abort BEFORE mutating election so no unresolved election
                            // ledger or runaway child is left behind.
                            if let deadlineUptime, (deadlineUptime - currentMonotonicTime()) < 3.0 {
                                ledgerPluginElectionWritten = false
                                pluginElectionRollbackState = "not-needed"
                                _ = writeUnifiedChangeLedger()
                                result.errors.append("extension-enable:-15")
                            } else {
                            let enableCmd = runner("/usr/bin/pluginkit", ["-e", "use", "-i", identifier])
                            if enableCmd.status != 0 {
                                result.errors.append("extension-enable:\(enableCmd.status)")
                            } else {
                                // Require bounded exact-path complete post-enable readback confirming a unique
                                // `enabled` (+) election before claiming success (H14-04, H22-21).
                                var postState = "absent"
                                var postStatus: Int32 = 0
                                var postComplete = true
                                for _ in 0..<3 {
                                    let postCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
                                    postStatus = postCmd.status
                                    postComplete = postCmd.isOutputComplete
                                    guard postCmd.status == 0 && postCmd.isOutputComplete else {
                                        postState = postCmd.isOutputComplete ? "read-failed" : "incomplete"
                                        break
                                    }
                                    postState = parsePluginElection(postCmd.output)
                                    if postState == "enabled" { break }
                                    if postState != "absent" { break }
                                }
                                if postStatus != 0 || !postComplete || postState != "enabled" {
                                    result.errors.append("extension-enable-unconfirmed:\(postState)")
                                }
                            }
                            }
                        }
                    }
                }
            }
            // When `lsregister` exited non-zero with an ambiguous Spotlight warning, require positive
            // complete `pluginkit` unique exact-path `enabled` readback before declaring registration succeeded (H9-22, H14-04, H22-21).
            if result.errors.isEmpty && hadAmbiguousLSWarning && verifyAmbiguousLSReadback {
                let verifyCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
                if verifyCmd.status != 0 || !verifyCmd.isOutputComplete || parsePluginElection(verifyCmd.output) != "enabled" {
                    result.errors.append("launchservices:\(lsCmd.status)")
                }
            }
        }

        // H23-14: Hoist verified, ownership-checked preference rollback helpers above preference
        // writes so late post-registration editor failures also reverse `displayOrder` and
        // `userHasOrdered` immediately while preserving any intervening user edits!
        let preferences = "com.apple.preferences.extensions.QuickLook"

        func rollbackDisplayOrderIfStillWritten() -> String? {
            guard ledgerOrderWritten || ledgerOrderIntent else { return nil }
            let live = orderSnapshotProvider().displayOrder
            switch live {
            case .unreadable:
                return "preview-order-readback-failed"
            case .valid(let current) where current == ledgerTargetOrder:
                let rb: RegistrationCommandResult
                if let prior = ledgerPriorOrder {
                    rb = runner("/usr/bin/defaults", ["write", preferences, "displayOrder", "-array"] + prior)
                } else {
                    rb = runner("/usr/bin/defaults", ["delete", preferences, "displayOrder"])
                }
                guard rb.status == 0 else {
                    return "preview-order-rollback:\(rb.status)"
                }
                let verified = orderSnapshotProvider().displayOrder
                let expected: SavedOrderState = ledgerPriorOrder.map { .valid($0) } ?? .absent
                guard verified == expected else { return "preview-order-readback-failed" }
                // Atomically retire `wroteDisplayOrder` after verified rollback so the installer
                // never rolls back displayOrder a second time over a later user change (H10-26).
                ledgerOrderWritten = false
                ledgerOrderIntent = false
                ledgerOrderObservedComplete = false
                return writeUnifiedChangeLedger() ? nil : "preview-order-ledger-failed"
            default:
                // Key was never written or already changed by user: retire our write intent cleanly (H10-26).
                if ledgerOrderWritten || ledgerOrderIntent {
                    ledgerOrderWritten = false
                    ledgerOrderIntent = false
                    ledgerOrderObservedComplete = false
                    if !writeUnifiedChangeLedger() { return "preview-order-ledger-failed" }
                }
                return nil
            }
        }

        func rollbackUserHasOrderedIfStillWritten() -> String? {
            guard ledgerFlagWritten || ledgerFlagIntent else { return nil }
            let live = orderSnapshotProvider().userHasOrdered
            switch live {
            case .unreadable:
                return "preview-order-readback-failed"
            case .valid(true):
                if ledgerPriorFlag == true {
                    ledgerFlagWritten = false
                    ledgerFlagIntent = false
                    ledgerFlagObservedComplete = false
                    return writeUnifiedChangeLedger() ? nil : "preview-order-ledger-failed"
                }
                let rb: RegistrationCommandResult
                if let prior = ledgerPriorFlag {
                    rb = runner("/usr/bin/defaults", ["write", preferences, "userHasOrdered", "-bool", prior ? "true" : "false"])
                } else {
                    rb = runner("/usr/bin/defaults", ["delete", preferences, "userHasOrdered"])
                }
                guard rb.status == 0 else {
                    return "preview-order-rollback:\(rb.status)"
                }
                let verified = orderSnapshotProvider().userHasOrdered
                let expected: SavedBoolState = ledgerPriorFlag.map { .valid($0) } ?? .absent
                guard verified == expected else { return "preview-order-readback-failed" }
                // Atomically retire `wroteUserHasOrdered` after verified rollback so the installer
                // never rolls back a subsequent user choice to set userHasOrdered=true (H10-26).
                ledgerFlagWritten = false
                ledgerFlagIntent = false
                ledgerFlagObservedComplete = false
                return writeUnifiedChangeLedger() ? nil : "preview-order-ledger-failed"
            default:
                ledgerFlagWritten = false
                ledgerFlagIntent = false
                ledgerFlagObservedComplete = false
                return writeUnifiedChangeLedger() ? nil : "preview-order-ledger-failed"
            }
        }

        if result.errors.isEmpty {
            // Re-read LIVE Quick Look preferences right before writing so concurrent user edits
            // made during codesign/lsregister/pluginkit are preserved (H6-02, H6-03).
            let beforeOrder = orderSnapshotProvider().displayOrder
            switch beforeOrder {
            case .unreadable:
                result.errors.append("preview-order:unreadable")
            default:
                let priorOrder: [String]? = {
                    if case .valid(let items) = beforeOrder { return items }
                    return nil
                }()
                // Freeze `priorFlag` ONLY immediately before writing `userHasOrdered` so concurrent
                // updates made during the `displayOrder` write are never overwritten on rollback (B9-22).
                var priorFlag: Bool? = nil
                let targetOrder = [identifier] + (priorOrder ?? []).filter { $0 != identifier }
                // H23-16: Preflight worst-case serialized ledger size (including both `priorOrder`
                // and `targetOrder` + `userHasOrdered` + terminal committed state) BEFORE mutating
                // Quick Look preferences or replacing the last readable baseline ledger on disk!
                if let effectiveLedgerPath, !effectiveLedgerPath.isEmpty {
                    let worstCaseFits = serializedUnifiedChangeLedgerData(
                        txState: "committed",
                        orderWritten: true,
                        orderIntent: true,
                        orderObservedComplete: true,
                        flagWritten: true,
                        flagIntent: true,
                        flagObservedComplete: true,
                        priorOrder: priorOrder,
                        targetOrder: targetOrder,
                        priorFlag: false,
                        pluginElectionWritten: ledgerPluginElectionWritten,
                        rollbackState: "retired-ledger-failed"
                    ) != nil
                    guard worstCaseFits else {
                        result.errors.append("preview-order-ledger-failed")
                        break
                    }
                }
                ledgerPriorOrder = priorOrder
                ledgerTargetOrder = targetOrder
                func writeChangeLedger() -> Bool {
                    ledgerPriorFlag = priorFlag
                    return writeUnifiedChangeLedger()
                }

                ledgerOrderWritten = true
                ledgerOrderIntent = true
                ledgerOrderObservedComplete = false
                guard writeChangeLedger() else {
                    // Reset in-memory ownership bit immediately when intent write fails so later
                    // ledger rewrites (e.g. election rollback) never claim a write we never performed (H13-20).
                    ledgerOrderWritten = false
                    ledgerOrderIntent = false
                    ledgerPriorOrder = nil
                    ledgerTargetOrder = []
                    result.errors.append("preview-order-ledger-failed")
                    break
                }
                let writeOrder = runner("/usr/bin/defaults", ["write", preferences, "displayOrder", "-array"] + targetOrder)
                if writeOrder.status != 0 {
                    result.errors.append("preview-order:\(writeOrder.status)")
                    if let rbError = rollbackDisplayOrderIfStillWritten() {
                        result.errors.append(rbError)
                    }
                } else {
                    ledgerOrderObservedComplete = true
                    // Fresh pre-write read of `userHasOrdered` RIGHT BEFORE writing it (B9-22).
                    let liveFlagBeforeWrite = orderSnapshotProvider().userHasOrdered
                    var flagStepSucceeded = true
                    switch liveFlagBeforeWrite {
                    case .unreadable:
                        result.errors.append("preview-order:unreadable")
                        if let orderRbError = rollbackDisplayOrderIfStillWritten() {
                            result.errors.append(orderRbError)
                        }
                        flagStepSucceeded = false
                    case .valid(true):
                        // Already `true` on disk (including a concurrent user update): skip writing and keep ledgerFlagWritten = false (B9-22).
                        priorFlag = true
                        ledgerPriorFlag = true
                        ledgerFlagWritten = false
                        ledgerFlagIntent = false
                        ledgerFlagObservedComplete = true
                        _ = writeChangeLedger()
                    case .absent, .valid(false):
                        if case .valid(let f) = liveFlagBeforeWrite { priorFlag = f } else { priorFlag = nil }
                        ledgerPriorFlag = priorFlag
                        ledgerFlagWritten = true
                        ledgerFlagIntent = true
                        ledgerFlagObservedComplete = false
                        guard writeChangeLedger() else {
                            // Reset in-memory ownership bit BEFORE rolling back displayOrder so the
                            // subsequent ledger write never publishes an unperformed userHasOrdered claim (H13-20).
                            ledgerFlagWritten = false
                            ledgerFlagIntent = false
                            result.errors.append("preview-order-ledger-failed")
                            if let orderRbError = rollbackDisplayOrderIfStillWritten() {
                                result.errors.append(orderRbError)
                            }
                            flagStepSucceeded = false
                            break
                        }
                        let writeFlag = runner("/usr/bin/defaults", ["write", preferences, "userHasOrdered", "-bool", "true"])
                        if writeFlag.status != 0 {
                            result.errors.append("preview-order:\(writeFlag.status)")
                            if let flagRbError = rollbackUserHasOrderedIfStillWritten() {
                                result.errors.append(flagRbError)
                            }
                            if let orderRbError = rollbackDisplayOrderIfStillWritten() {
                                result.errors.append(orderRbError)
                            }
                            flagStepSucceeded = false
                        } else {
                            ledgerFlagObservedComplete = true
                        }
                    }

                    if flagStepSucceeded {
                        let verifiedAfter = orderSnapshotProvider()
                        // H12-17, H22-19: Immediately retire ownership of EVERY readable diverged
                        // field from this first verification snapshot (even when the sibling field
                        // is unreadable) and persist retirement BEFORE any subsequent rollback read.
                        var retiredDivergedOwnership = false
                        if verifiedAfter.userHasOrdered != .unreadable && verifiedAfter.userHasOrdered != .valid(true),
                           (ledgerFlagWritten || ledgerFlagIntent) {
                            ledgerFlagWritten = false
                            ledgerFlagIntent = false
                            ledgerFlagObservedComplete = false
                            retiredDivergedOwnership = true
                        }
                        if verifiedAfter.displayOrder != .unreadable && verifiedAfter.displayOrder != .valid(targetOrder),
                           (ledgerOrderWritten || ledgerOrderIntent) {
                            ledgerOrderWritten = false
                            ledgerOrderIntent = false
                            ledgerOrderObservedComplete = false
                            retiredDivergedOwnership = true
                        }
                        if retiredDivergedOwnership && !writeChangeLedger() {
                            result.errors.append("preview-order-ledger-failed")
                        }

                        if verifiedAfter.displayOrder == .unreadable || verifiedAfter.userHasOrdered == .unreadable {
                            result.errors.append("preview-order-readback-failed")
                            if ledgerFlagWritten || ledgerFlagIntent {
                                if let flagRbError = rollbackUserHasOrderedIfStillWritten(),
                                   flagRbError != "preview-order-readback-failed" {
                                    result.errors.append(flagRbError)
                                }
                            }
                            if ledgerOrderWritten || ledgerOrderIntent {
                                if let orderRbError = rollbackDisplayOrderIfStillWritten(),
                                   orderRbError != "preview-order-readback-failed" {
                                    result.errors.append(orderRbError)
                                }
                            }
                        } else if verifiedAfter.displayOrder != .valid(targetOrder) || verifiedAfter.userHasOrdered != .valid(true) {
                            result.errors.append("preview-order-unconfirmed")
                            // Re-read and roll back ONLY fields still owned by this repair attempt.
                            if ledgerFlagWritten || ledgerFlagIntent {
                                if let flagRbError = rollbackUserHasOrderedIfStillWritten() {
                                    result.errors.append(flagRbError)
                                }
                            }
                            if ledgerOrderWritten || ledgerOrderIntent {
                                if let orderRbError = rollbackDisplayOrderIfStillWritten() {
                                    result.errors.append(orderRbError)
                                }
                            }
                        } else {
                            let reset = runner("/usr/bin/qlmanage", ["-r"])
                            if reset.status != 0 { result.warnings.append("cache-reset:\(reset.status)") }
                        }
                    }
                }
            }
        }

        // H22-05: Always perform final post-registration editor verification (even if downstream
        // steps failed), distinguishing POSITIVE self-takeover (live handler became FluxMarkdown
        // while prior was third-party A/B) from unavailable evidence (`nil`) or a new third-party
        // choice C. Conditionally restore any still-hijacked roles, verify, and keep the ledger
        // active with `editorsRestored = false` if restoration fails or self-takeover persists!
        var hadRemainingSelfTakeover = false
        do {
            // H23-15: Freeze the complete verification target map ONCE from the initial pass and
            // restrict any late restoration strictly to identified hijacked UTIs so repairing one
            // late change never overwrites verification targets for other file types!
            let frozenVerificationRoles = effectiveVerificationRoles

            func delayedTakeoverTargets() -> [String: String] {
                var hijacked: [String: String] = [:]
                for type in types {
                    let effective = frozenVerificationRoles[type]
                    let expectedAll = effective?.all ?? preRegisterBaseline[type] ?? explicitEditors?[type]
                    if let roleHandlersProvider, let expectedRole = effective ?? preRegisterRoles[type] {
                        let liveRole = roleHandlersProvider(type)
                        // H31-06: Match `restoreSingleUTIRoles` and final verification by falling
                        // back to `expectedAll` whenever an earlier `.viewer` or `.editor` role was
                        // nil, while preserving any newly chosen third-party handler.
                        let effectiveExpectedViewer = expectedRole.viewer ?? expectedAll
                        let effectiveExpectedEditor = expectedRole.editor ?? expectedAll
                        let acceptedForType = acceptedAbsentRolesByType[type] ?? []
                        let viewerHijacked = !acceptedForType.contains(LSRolesMask.viewer.rawValue)
                            && effectiveExpectedViewer.map { !isSelfApp($0) } == true
                            && isSelfApp(liveRole.viewer)
                        let editorHijacked = !acceptedForType.contains(LSRolesMask.editor.rawValue)
                            && effectiveExpectedEditor.map { !isSelfApp($0) } == true
                            && isSelfApp(liveRole.editor)
                        let hasDistinctPrior = (expectedRole.viewer != nil && expectedRole.editor != nil && !sameApp(expectedRole.viewer, expectedRole.editor))
                        let allHijacked = !hasDistinctPrior && expectedAll.map { !isSelfApp($0) } == true && isSelfApp(liveRole.all ?? currentEditorProvider(type))
                        if viewerHijacked || editorHijacked || allHijacked {
                            if let prior = expectedAll ?? expectedRole.editor ?? expectedRole.viewer {
                                hijacked[type] = prior
                            }
                        }
                    } else if let expectedAll, !isSelfApp(expectedAll), isSelfApp(currentEditorProvider(type)) {
                        hijacked[type] = expectedAll
                    }
                }
                return hijacked
            }

            let delayedHijacks = delayedTakeoverTargets()
            if !delayedHijacks.isEmpty {
                let lateRestoreErrors = performRoleAwareRestore(targets: delayedHijacks, subsetOnly: true)
                result.errors += lateRestoreErrors
            }

            var checkedPriorRoles = 0
            var unconfirmed = false
            var hasUnresolvedNonSelfPriorRole = false
            var thirdPartyChanged = false

            func verifyHandler(expected: String?, actual: String?, forType type: String) {
                guard let expected else { return }
                checkedPriorRoles += 1
                if isSelfApp(expected) {
                    if actual == nil {
                        unconfirmed = true
                    } else if !isSelfApp(actual) {
                        thirdPartyChanged = true
                    }
                } else {
                    if isSelfApp(actual) {
                        hadRemainingSelfTakeover = true
                        unconfirmed = true
                    } else if actual == nil {
                        unconfirmed = true
                        hasUnresolvedNonSelfPriorRole = true
                    } else if !sameApp(actual, expected) {
                        // If a distinct role changed to an identifier WE wrote for another role (e.g. B -> A),
                        // treat that as unconfirmed/clobbered rather than preserved (H9-02, H27-14).
                        if let afterLower = actual?.lowercased(),
                           wroteHandlersByType[type]?.contains(afterLower) == true {
                            unconfirmed = true
                            hasUnresolvedNonSelfPriorRole = true
                        } else {
                            thirdPartyChanged = true
                        }
                    }
                }
            }

            for type in types {
                let effective = frozenVerificationRoles[type]
                let priorAll = effective?.all ?? preRegisterBaseline[type] ?? explicitEditors?[type]
                let postAll = currentEditorProvider(type)
                if let roleHandlersProvider, let expectedRole = effective ?? preRegisterRoles[type] {
                    let postRole = roleHandlersProvider(type)
                    let roleChecks: [(LSRolesMask, String?, String?)] = [
                        (.viewer, expectedRole.viewer, postRole.viewer),
                        (.editor, expectedRole.editor, postRole.editor),
                    ]
                    let hasDistinctPrior = (expectedRole.viewer != nil && expectedRole.editor != nil && !sameApp(expectedRole.viewer, expectedRole.editor))
                    if !hasDistinctPrior {
                        verifyHandler(expected: priorAll, actual: postAll, forType: type)
                    }
                    for (roleMask, beforeHandler, afterHandler) in roleChecks {
                        if let beforeHandler {
                            verifyHandler(expected: beforeHandler, actual: afterHandler, forType: type)
                        } else if let priorAll, !isSelfApp(priorAll), isSelfApp(afterHandler) {
                            // H29-07 + #91/#92: Accept FluxMarkdown filling a previously absent
                            // role only when LaunchServices refused to bind `priorAll` into that
                            // role while preserving `.all` and any originally-present sibling role.
                            if acceptedAbsentRolesByType[type]?.contains(roleMask.rawValue) != true {
                                hadRemainingSelfTakeover = true
                                unconfirmed = true
                            }
                        }
                    }
                } else {
                    verifyHandler(expected: priorAll, actual: postAll, forType: type)
                }
            }

            if hadRemainingSelfTakeover {
                if !result.errors.contains(where: { $0.hasPrefix("editor-restore") }) {
                    result.errors.append("editor-restore-unconfirmed")
                }
                result.editorVerificationStatus = .unconfirmed
            } else if result.succeeded {
                if unconfirmed {
                    result.editorVerificationStatus = .unconfirmed
                    if !result.warnings.contains("editor-preservation-unconfirmed") {
                        result.warnings.append("editor-preservation-unconfirmed")
                    }
                } else if thirdPartyChanged {
                    result.editorVerificationStatus = .thirdPartyChanged
                } else if checkedPriorRoles > 0 {
                    result.editorVerificationStatus = .preserved
                } else {
                    result.editorVerificationStatus = .noPriorEditor
                }
            }

            // H27-14: Never erase the owned pending baseline ledger when any non-self prior role
            // could not be confirmed (`actual == nil` or clobbered by a self-written handler) on a
            // failed repair, so startup reconciliation still restores a later FluxMarkdown takeover!
            ledgerEditorsRestored = !hadRemainingSelfTakeover
                && !hasUnresolvedNonSelfPriorRole
                && !result.errors.contains { $0.hasPrefix("editor-restore") }
            if ownsDefaultGUILedger && !result.errors.isEmpty {
                _ = writeUnifiedChangeLedger()
            }
        }

        // H23-14: On ANY terminal failure (including late post-registration editor restoration or
        // verification failures after preferences were written), immediately perform ownership-checked
        // verified rollbacks of `userHasOrdered` and `displayOrder` while preserving intervening user edits!
        if !result.errors.isEmpty {
            if ledgerFlagWritten || ledgerFlagIntent {
                if let flagRbError = rollbackUserHasOrderedIfStillWritten(),
                   !result.errors.contains(flagRbError) {
                    result.errors.append(flagRbError)
                }
            }
            if ledgerOrderWritten || ledgerOrderIntent {
                if let orderRbError = rollbackDisplayOrderIfStillWritten(),
                   !result.errors.contains(orderRbError) {
                    result.errors.append(orderRbError)
                }
            }
        }

        // If repair failed AFTER we transitioned an implicit default, absent, or disabled Quick Look
        // extension to an explicit `+` election, use the shared rollback decision requiring exact-path
        // verified readback so an empty listing never retires a pending disabled rollback (B10-16, H13-21, H16-07).
        if !result.errors.isEmpty && ledgerPluginElectionWritten && (priorPluginElection == "disabled" || priorPluginElection == "default" || priorPluginElection == "absent") {
            func retireElectionLedgerOrReportFailure() {
                ledgerPluginElectionWritten = false
                pluginElectionRollbackState = "retired"
                if !writeUnifiedChangeLedger() {
                    pluginElectionRollbackState = "retired-ledger-failed"
                    result.errors.append("extension-election-ledger-retire-failed")
                }
            }
            if reconcilePluginElectionRollback(priorElection: priorPluginElection, expectedExtension: extensionURL, runner: runner) == .reconciled {
                retireElectionLedgerOrReportFailure()
            } else {
                pluginElectionRollbackState = "pending"
                _ = writeUnifiedChangeLedger()
                result.errors.append("extension-election-rollback-failed")
            }
        }

        // H15-01, H22-22, H28-12: For an app-owned repair where all Quick Look changes succeeded:
        // - If editor verification ALSO completed (`ledgerEditorsRestored == true`), durably persist
        //   terminal `transactionState = "committed"` and remove the ledger.
        // - If a non-self prior editor role stayed unconfirmed (`ledgerEditorsRestored == false`),
        //   commit the successful Quick Look changes separately while retaining ONLY the active
        //   pending editor-role baselines so startup reconciliation restores a confirmed FluxMarkdown
        //   takeover without rolling back successful extension/order changes or overriding an
        //   independent third-party choice!
        // Installer-owned `FLUX_QL_CHANGE_LEDGER` keeps its separate pending-rollback contract.
        if ownsDefaultGUILedger, let effectiveLedgerPath {
            let targetURL = URL(fileURLWithPath: effectiveLedgerPath)
            if result.errors.isEmpty {
                if ledgerEditorsRestored {
                    let previousTxState = transactionState
                    let previousElectionState = pluginElectionRollbackState
                    transactionState = "committed"
                    if pluginElectionRollbackState == "pending" {
                        pluginElectionRollbackState = "committed"
                    }
                    if !writeUnifiedChangeLedger() {
                        transactionState = previousTxState
                        pluginElectionRollbackState = previousElectionState
                        result.errors.append("repair-commit-ledger-failed")
                    } else if readTransactionID(at: targetURL) == transactionID {
                        try? FileManager.default.removeItem(at: targetURL)
                    }
                } else {
                    let prevOrderWritten = ledgerOrderWritten
                    let prevOrderIntent = ledgerOrderIntent
                    let prevFlagWritten = ledgerFlagWritten
                    let prevFlagIntent = ledgerFlagIntent
                    let prevPluginWritten = ledgerPluginElectionWritten
                    let prevElectionState = pluginElectionRollbackState
                    // Commit successful Quick Look changes so startup reconciliation never rolls
                    // them back, while keeping `transactionState = "active"` and `editorsRestored = false`.
                    ledgerOrderWritten = false
                    ledgerOrderIntent = false
                    ledgerFlagWritten = false
                    ledgerFlagIntent = false
                    ledgerPluginElectionWritten = false
                    if pluginElectionRollbackState == "pending" {
                        pluginElectionRollbackState = "committed"
                    }
                    if !writeUnifiedChangeLedger() {
                        ledgerOrderWritten = prevOrderWritten
                        ledgerOrderIntent = prevOrderIntent
                        ledgerFlagWritten = prevFlagWritten
                        ledgerFlagIntent = prevFlagIntent
                        ledgerPluginElectionWritten = prevPluginWritten
                        pluginElectionRollbackState = prevElectionState
                        result.errors.append("repair-commit-ledger-failed")
                    }
                }
            } else if ledgerEditorsRestored
                        && !ledgerOrderWritten && !ledgerOrderIntent
                        && !ledgerFlagWritten && !ledgerFlagIntent
                        && pluginElectionRollbackState != "pending" {
                // Failed repair whose system changes were all verified rolled back / never started:
                // retire this transaction cleanly if our transaction ID is still current.
                if readTransactionID(at: targetURL) == transactionID {
                    try? FileManager.default.removeItem(at: targetURL)
                }
            }
        }
        result.priorPluginElection = priorPluginElection
        result.pluginElectionRollbackState = pluginElectionRollbackState
        return result
    }

    /// Extracts the absolute extension path field from a `pluginkit -m -A -D -v` line so matching
    /// compares exact canonical full paths instead of suffix substrings (avoiding false positives across volumes).
    private static func extractedPluginKitPath(from line: Substring) -> String? {
        if let tabSlash = line.range(of: "\t/") {
            return String(line[line.index(after: tabSlash.lowerBound)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let spaceSlash = line.range(of: " /") {
            return String(line[line.index(after: spaceSlash.lowerBound)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    /// Shared parser with `classifyPluginElection` so diagnostics and repair never contradict each
    /// other on unversioned rows (space/tab after identifier) or conflicting `+`/`-` elections (H17-30).
    static func registrationSummary(_ output: String, expectedExtension: URL) -> [String: String] {
        let entries = output.split(separator: "\n").filter { matchesExpectedPluginIdentifier($0) }
        let expectedStd = expectedExtension.standardizedFileURL.path
        let expectedCanonical = expectedExtension.resolvingSymlinksInPath().standardizedFileURL.path
        let matching = entries.filter { line in
            guard let rawPath = extractedPluginKitPath(from: line) else { return false }
            let candidateURL = URL(fileURLWithPath: rawPath)
            let candidateStd = candidateURL.standardizedFileURL.path
            let candidateCanonical = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
            return candidateStd == expectedStd || candidateCanonical == expectedCanonical
        }
        let election = classifyPluginElection(output, expectedExtension: expectedExtension)
        return ["registeredCopies": String(entries.count),
                "installedCopyRegistered": String(!matching.isEmpty),
                "installedCopyEnabled": String(election == "enabled"),
                "installedCopyElection": election,
                "otherRegisteredCopies": String(entries.count - matching.count)]
    }

    /// Read-only, path-free pending repair ledger status for `--quicklook-diagnostics` (H29-25).
    /// Creates no lock files or directories and never echoes paths or raw JSON contents.
    /// Side-effect-free schema and required-field classifier shared between `--quicklook-diagnostics`
    /// and startup repair reconciliation so invalid schema-2 records (e.g. `committed` without
    /// `transactionID`) or unsupported numeric schemas are never reported as valid states (H30-13).
    enum RepairLedgerClassification: Equatable {
        case committed(schemaVersion: Int?, transactionID: String?)
        case active(schemaVersion: Int?, transactionID: String?)
        case unsupportedSchema
        case invalid
    }

    static func classifyRepairLedgerRecord(_ json: [String: Any]) -> RepairLedgerClassification {
        let schemaVersion: Int?
        if let rawSchema = json["schemaVersion"] {
            guard let versionNum = strictInt(rawSchema) else {
                return .invalid
            }
            guard versionNum == 1 || versionNum == 2 else {
                return .unsupportedSchema
            }
            schemaVersion = versionNum
        } else {
            schemaVersion = nil
        }

        if schemaVersion == 2 {
            guard let txID = json["transactionID"] as? String, !txID.isEmpty else {
                return .invalid
            }
            guard let txState = json["transactionState"] as? String else {
                return .invalid
            }
            if txState == "committed" {
                return .committed(schemaVersion: 2, transactionID: txID)
            }
            if txState == "active" {
                return validateCompleteActiveV2Ledger(json) ? .active(schemaVersion: 2, transactionID: txID) : .invalid
            }
            return .invalid
        }

        if let rawTxState = json["transactionState"] {
            guard let txState = rawTxState as? String else {
                return .invalid
            }
            let txID = json["transactionID"] as? String
            if txState == "committed" {
                return .committed(schemaVersion: schemaVersion, transactionID: txID)
            }
            if txState == "active" {
                return .active(schemaVersion: schemaVersion, transactionID: txID)
            }
            return .invalid
        }
        // Valid legacy schema-nil/v1 ledger written before `transactionState` existed.
        return .active(schemaVersion: schemaVersion, transactionID: json["transactionID"] as? String)
    }

    private enum LoadedRepairLedger {
        case missing
        case unreadable
        case classified(json: [String: Any], classification: RepairLedgerClassification, recoveredLegacyOversized: Bool)
    }

    /// Read-only bounded repair ledger loader shared by BOTH `--quicklook-diagnostics` and
    /// `reconcilePendingRepairLedger`, applying the same 256 KiB cap and 2 MiB valid legacy
    /// schema-2 fallback without ever deleting or mutating files (H23-16, H35-14).
    private static func loadAndClassifyRepairLedger(at targetURL: URL) -> LoadedRepairLedger {
        let rawData: Data
        let recoveredLegacyOversized: Bool
        switch readBoundedLedgerFile(at: targetURL) {
        case .missing:
            return .missing
        case .unreadable:
            guard ledgerFileReaderForTesting == nil,
                  case .data(let legacyData) = readBoundedLedgerFile(at: targetURL, maxBytes: maxLegacyOversizedLedgerRecoveryBytes),
                  let legacyJSON = try? JSONSerialization.jsonObject(with: legacyData) as? [String: Any],
                  strictInt(legacyJSON["schemaVersion"]) == 2,
                  let legacyTxID = legacyJSON["transactionID"] as? String, !legacyTxID.isEmpty,
                  ((legacyJSON["transactionState"] as? String) == "committed" || validateCompleteActiveV2Ledger(legacyJSON)) else {
                return .unreadable
            }
            rawData = legacyData
            recoveredLegacyOversized = true
        case .data(let data):
            rawData = data
            recoveredLegacyOversized = false
        }
        guard let json = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
            return .unreadable
        }
        return .classified(
            json: json,
            classification: classifyRepairLedgerRecord(json),
            recoveredLegacyOversized: recoveredLegacyOversized
        )
    }

    static func readOnlyPendingLedgerStatus(at ledgerURL: URL? = nil) -> String {
        let targetURL = ledgerURL ?? resolvedDefaultGUILedgerURL()
        guard ledgerPathNeedsInspection(at: targetURL) else {
            return "none"
        }
        switch loadAndClassifyRepairLedger(at: targetURL) {
        case .missing:
            return "none"
        case .unreadable:
            return "unreadable"
        case .classified(_, let classification, _):
            switch classification {
            case .committed:
                return "committed"
            case .active:
                return "active"
            case .unsupportedSchema:
                return "unsupported"
            case .invalid:
                return "unreadable"
            }
        }
    }

    static func diagnosticSummary(
        appURL: URL = Bundle.main.bundleURL,
        fileURL: URL? = nil,
        runner: Runner? = nil,
        timedRunner: ((String, [String], TimeInterval) -> RegistrationCommandResult)? = nil,
        deadlineUptime: TimeInterval? = nil,
        uptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        orderProvider: (() -> [String])? = nil,
        orderStateProvider: () -> SavedOrderState = { currentOrderState() },
        editorProvider: (String) -> String? = currentEditor,
        defaultsStore: UserDefaults = .standard,
        ledgerURL: URL? = nil
    ) -> String {
        // R62 H-F08: Share one monotonic inner deadline across sequential `pluginkit` and
        // `codesign` probes, reserving termination/pipe-drain cleanup time and reporting
        // inconclusive timeout immediately when insufficient budget remains to launch a probe.
        let cleanupReservePerProbe: TimeInterval = 1.5
        let minimumUsefulProbeBudget: TimeInterval = 0.25
        func runProbe(
            _ executable: String,
            _ arguments: [String],
            capSeconds: TimeInterval,
            reserveAfter: TimeInterval
        ) -> RegistrationCommandResult {
            if let deadlineUptime {
                let remaining = deadlineUptime - uptimeProvider() - reserveAfter - cleanupReservePerProbe
                guard remaining >= minimumUsefulProbeBudget else {
                    return RegistrationCommandResult(status: -15, output: "")
                }
                let budget = min(capSeconds, remaining)
                if let timedRunner {
                    return timedRunner(executable, arguments, budget)
                }
                if let runner {
                    return runner(executable, arguments)
                }
                return run(executable, arguments, timeout: budget)
            }
            if let timedRunner {
                return timedRunner(executable, arguments, capSeconds)
            }
            if let runner {
                return runner(executable, arguments)
            }
            return run(executable, arguments, timeout: capSeconds)
        }

        let ext = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let registration = runProbe("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier], capSeconds: 12.0, reserveAfter: 2.0)
        var fields: [String: String]
        if registration.status == 0 && registration.isOutputComplete {
            fields = registrationSummary(registration.output, expectedExtension: ext)
        } else {
            // Keep failed or truncated pluginkit queries inconclusive rather than parsing partial output as positive (H17-30, H22-21).
            fields = [
                "registrationQuery": registration.isOutputComplete ? "failed" : "incomplete",
                "registeredCopies": "unknown",
                "installedCopyRegistered": "unknown",
                "installedCopyEnabled": "unknown",
                "installedCopyElection": "unknown",
                "otherRegisteredCopies": "unknown",
            ]
        }
        let sigStatus = QuickLookSignatureStatus.classify(
            status: runProbe("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path], capSeconds: 12.0, reserveAfter: 0.0).status
        )
        fields["signature"] = sigStatus.rawValue
        fields["extensionVersion"] = Bundle(url: ext)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        if let orderProvider {
            fields["firstInSavedOrder"] = String(orderProvider().first == identifier)
        } else {
            switch orderStateProvider() {
            case .valid(let items):
                fields["firstInSavedOrder"] = String(items.first == identifier)
            case .absent:
                fields["firstInSavedOrder"] = "absent"
            case .unreadable:
                fields["firstInSavedOrder"] = "unreadable"
            }
        }
        fields["defaultMarkdownEditor"] = editorProvider("net.daringfireball.markdown") ?? "unknown"
        fields["pendingRepairLedger"] = readOnlyPendingLedgerStatus(at: ledgerURL)
        fields["diagnosticSessionSchema"] = "2"
        fields["actualFinderProvider"] = "unknown-registration-is-not-runtime-proof"
        let latestProbe = defaultsStore.string(forKey: "quickLookLastProbeResult") ?? "not-run"
        fields["lastExplicitPreviewTest"] = latestProbe
        fields["lastExplicitPreviewTestVersion"] = defaultsStore.string(forKey: "quickLookLastProbeVersion") ?? "unknown"
        if let date = defaultsStore.object(forKey: "quickLookLastProbeDate") as? Date {
            fields["lastExplicitPreviewTestAt"] = ISO8601DateFormatter().string(from: date)
        }
        if (latestProbe == "evidence-unavailable" || latestProbe == "setup-failed"),
           let verifiedResult = defaultsStore.string(forKey: "quickLookLastVerifiedProbeResult"),
           ["rendered", "unconfirmed"].contains(verifiedResult) {
            fields["lastVerifiedPreviewTest"] = verifiedResult
            fields["lastVerifiedPreviewTestVersion"] = defaultsStore.string(forKey: "quickLookLastVerifiedProbeVersion") ?? "unknown"
            if let verifiedDate = defaultsStore.object(forKey: "quickLookLastVerifiedProbeDate") as? Date {
                fields["lastVerifiedPreviewTestAt"] = ISO8601DateFormatter().string(from: verifiedDate)
            }
        }
        if let fileURL {
            fields["documentUTI"] = (try? fileURL.resourceValues(forKeys: [.typeIdentifierKey]))?.typeIdentifier ?? "unknown"
        }
        // All exported values are scalar identifiers/status; never include command output or paths.
        return "\n\n## Quick Look diagnostics\n" + fields.keys.sorted().map { key in
            let value = fields[key]!
            let safe = value.count <= 160 && value.range(of: "^[A-Za-z0-9_.:+-]+$", options: .regularExpression) != nil
            return "- \(key): \(safe ? value : "invalid")"
        }.joined(separator: "\n")
    }

    static func currentOrderPreferencesSnapshot(
        domainProvider: () -> [String: Any]? = { UserDefaults.standard.persistentDomain(forName: "com.apple.preferences.extensions.QuickLook") }
    ) -> OrderPreferencesSnapshot {
        guard let domain = domainProvider() else {
            return OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent)
        }
        let orderState: SavedOrderState
        if let rawOrder = domain["displayOrder"] {
            if let list = rawOrder as? [String] {
                orderState = .valid(list)
            } else {
                orderState = .unreadable
            }
        } else {
            orderState = .absent
        }

        let flagState: SavedBoolState
        if let rawFlag = domain["userHasOrdered"] {
            if let boolVal = strictBool(rawFlag) {
                flagState = .valid(boolVal)
            } else {
                flagState = .unreadable
            }
        } else {
            flagState = .absent
        }
        return OrderPreferencesSnapshot(displayOrder: orderState, userHasOrdered: flagState)
    }

    static func currentOrderState() -> SavedOrderState {
        currentOrderPreferencesSnapshot().displayOrder
    }

    static func currentOrder() -> [String] {
        if case .valid(let items) = currentOrderState() { return items }
        return []
    }

    enum EditorBaselineReconcileOutcome: Equatable {
        case succeeded
        case failed(stage: String, reason: IncidentReason)
    }

    /// B05 / H-03 / H-04 / H-14: Reconciles interrupted vendor-installer default Markdown editor
    /// takeovers from a persisted pre-registration baseline JSON (either a validated schema-1/2
    /// change ledger or a flat `[uti: bundleID]` snapshot captured from `--default-md-state`).
    /// Uses the bounded regular-file reader under the shared global repair lock, validates schema,
    /// restoration flags, UTIs, role names, and bundle IDs before honoring completion or restoring,
    /// and returns a safe structured failure stage for CLI guidance and feedback reporting.
    static func reconcileEditorBaselineDetailed(
        from baselineURL: URL,
        currentEditorProvider: ((String) -> String?)? = nil,
        setEditorProvider: ((String, String) -> OSStatus)? = nil,
        roleHandlersProvider: ((String) -> EditorRoleHandlers)? = nil,
        setRoleHandlerProvider: ((String, LSRolesMask, String) -> OSStatus)? = nil,
        savedHandlersProvider: (() -> [[String: Any]])? = nil
    ) -> EditorBaselineReconcileOutcome {
        let appIdentifier = "com.xykong.Markdown"
        let savedHandlers = (savedHandlersProvider ?? { savedEditorHandlers() })()
        let effectiveCurrent: (String) -> String? = currentEditorProvider ?? { currentEditor($0) }
        let effectiveSet: (String, String) -> OSStatus = setEditorProvider ?? { setEditor($0, $1) }
        let effectiveRoleRead: (String) -> EditorRoleHandlers = roleHandlersProvider ?? { currentRoleHandlers($0) }
        let effectiveRoleSet: (String, LSRolesMask, String) -> OSStatus = setRoleHandlerProvider ?? { setRoleHandler($0, role: $1, $2) }

        @inline(__always) func sameApp(_ lhs: String?, _ rhs: String?) -> Bool {
            switch (lhs, rhs) {
            case let (a?, b?): return a.caseInsensitiveCompare(b) == .orderedSame
            case (nil, nil): return true
            default: return false
            }
        }
        @inline(__always) func isSelfApp(_ value: String?) -> Bool {
            value?.caseInsensitiveCompare(appIdentifier) == .orderedSame
        }

        let lockOutcome = withCoordinatedLedgerLock(for: baselineURL, createParentDirectory: false) { () -> EditorBaselineReconcileOutcome in
            let rawObj: [String: Any]
            switch readBoundedLedgerFile(at: baselineURL) {
            case .data(let loaded):
                guard let parsed = try? JSONSerialization.jsonObject(with: loaded) as? [String: Any] else {
                    return .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
                }
                rawObj = parsed
            case .missing:
                return .failed(stage: "reconcile-read-baseline", reason: .operationFailed)
            case .unreadable:
                // R40 F-05: Share the bounded 2 MiB valid legacy schema-2 recovery reader with
                // `--reconcile-editor-state` while keeping the 256 KiB cap for flat, role-handlers,
                // schema-1, invalid, or >2 MiB files.
                guard case .data(let legacyData) = readBoundedLedgerFile(at: baselineURL, maxBytes: maxLegacyOversizedLedgerRecoveryBytes),
                      let legacyJSON = try? JSONSerialization.jsonObject(with: legacyData) as? [String: Any],
                      strictInt(legacyJSON["schemaVersion"]) == 2,
                      let legacyTxID = legacyJSON["transactionID"] as? String, !legacyTxID.isEmpty,
                      ((legacyJSON["transactionState"] as? String) == "committed" || validateCompleteActiveV2Ledger(legacyJSON)) else {
                    return .failed(stage: "reconcile-read-baseline", reason: .operationFailed)
                }
                rawObj = legacyJSON
            }

            let isRoleHandlersBaseline = (rawObj["format"] as? String) == "role-handlers"
            let ledgerKeys: Set<String> = [
                "schemaVersion", "transactionID", "transactionState",
                "editorsRestored", "preEditorRoles", "preEditors"
            ]
            let isLedgerObject = !isRoleHandlersBaseline && !ledgerKeys.isDisjoint(with: rawObj.keys)

            let decodedRoles: [String: [String: String]]?
            let decodedLegacy: [String: String]?
            if isRoleHandlersBaseline {
                guard Set(rawObj.keys) == Set(["format", "schemaVersion", "roles"]),
                      strictInt(rawObj["schemaVersion"]) == 1,
                      let roles = rawObj["roles"] as? [String: [String: String]],
                      validEditorRoleMap(roles) else {
                    return .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
                }
                decodedRoles = roles
                decodedLegacy = nil
            } else if isLedgerObject {
                let classification = classifyRepairLedgerRecord(rawObj)
                switch classification {
                case .unsupportedSchema, .invalid:
                    return .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
                case .committed, .active:
                    break
                }
                let editorsRestoredFlag: Bool?
                if let rawRestored = rawObj["editorsRestored"] {
                    guard let parsedBool = strictBool(rawRestored) else {
                        return .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
                    }
                    editorsRestoredFlag = parsedBool
                } else {
                    editorsRestoredFlag = nil
                }

                let hasPreRoles = rawObj["preEditorRoles"] != nil && !(rawObj["preEditorRoles"] is NSNull)
                let hasPreEditors = rawObj["preEditors"] != nil && !(rawObj["preEditors"] is NSNull)
                if hasPreRoles {
                    guard let roles = rawObj["preEditorRoles"] as? [String: [String: String]],
                          validEditorRoleMap(roles) else {
                        return .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
                    }
                    decodedRoles = roles
                } else {
                    decodedRoles = nil
                }
                if hasPreEditors {
                    guard let editors = rawObj["preEditors"] as? [String: String],
                          validEditorState(editors) else {
                        return .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
                    }
                    decodedLegacy = editors
                } else {
                    decodedLegacy = nil
                }

                if case .committed = classification {
                    return .succeeded
                }
                if editorsRestoredFlag == true {
                    return .succeeded
                }
                guard decodedRoles != nil || decodedLegacy != nil else {
                    return .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
                }
            } else {
                guard let flat = rawObj as? [String: String], validEditorState(flat) else {
                    return .failed(stage: "reconcile-read-baseline", reason: .invalidInput)
                }
                decodedRoles = nil
                decodedLegacy = flat
            }

            let roleUTIs: Set<String> = decodedRoles.map { Set($0.keys) } ?? []
            let legacyUTIs: Set<String> = decodedLegacy.map { Set($0.keys) } ?? []
            let coveredUTIs = roleUTIs.union(legacyUTIs)
            var allOK = true

            for uti in coveredUTIs.sorted() {
                if let roleDict = decodedRoles?[uti] {
                    let preAll = roleDict["all"]
                    let preViewer = roleDict["viewer"]
                    let preEditor = roleDict["editor"]
                    let hasAnyRoleValue = [preAll, preViewer, preEditor].contains { val in
                        if let val, !val.isEmpty { return true }
                        return false
                    }
                    if hasAnyRoleValue {
                        // #91: Treat absent-app self-fallback triples (`all == com.xykong.Markdown`
                        // with third-party fallback roles and no explicit non-self LSHandlers role)
                        // as already satisfied rather than overwriting the user's FluxMarkdown default.
                        if isAbsentAppSelfRoleFallback(
                            for: uti,
                            all: preAll,
                            viewer: preViewer,
                            editor: preEditor,
                            handlers: savedHandlers
                        ), (decodedLegacy?[uti] == nil || isSelfApp(decodedLegacy?[uti])) {
                            continue
                        }
                        let roleOutcome = restoreSingleUTIRoles(
                            uti: uti,
                            targetAll: preAll,
                            targetViewer: preViewer,
                            targetEditor: preEditor,
                            roleHandlersProvider: effectiveRoleRead,
                            setRoleHandlerProvider: effectiveRoleSet,
                            savedHandlers: savedHandlers
                        )
                        let postLive = effectiveRoleRead(uti)
                        let hasDistinctSaved = (preViewer != nil && preEditor != nil && !sameApp(preViewer, preEditor))
                        let viewerAcceptedAbsent = roleOutcome.acceptedUnassignableAbsentRoles.contains(LSRolesMask.viewer.rawValue)
                        let editorAcceptedAbsent = roleOutcome.acceptedUnassignableAbsentRoles.contains(LSRolesMask.editor.rawValue)
                        let viewerUnsettled = (preViewer.map { !isSelfApp($0) } == true && (postLive.viewer == nil || isSelfApp(postLive.viewer)))
                            || (preViewer == nil && !viewerAcceptedAbsent && preAll.map { !isSelfApp($0) } == true && isSelfApp(postLive.viewer))
                        let editorUnsettled = (preEditor.map { !isSelfApp($0) } == true && (postLive.editor == nil || isSelfApp(postLive.editor)))
                            || (preEditor == nil && !editorAcceptedAbsent && preAll.map { !isSelfApp($0) } == true && isSelfApp(postLive.editor))
                        let observedAll = postLive.all ?? effectiveCurrent(uti)
                        let allUnsettled = !hasDistinctSaved
                            && preAll.map { !isSelfApp($0) } == true
                            && (observedAll == nil || isSelfApp(observedAll))
                        if !roleOutcome.errors.isEmpty || viewerUnsettled || editorUnsettled || allUnsettled {
                            allOK = false
                        }
                        continue
                    }
                }

                if let priorHandler = decodedLegacy?[uti], !priorHandler.isEmpty {
                    guard !isSelfApp(priorHandler) else { continue }
                    let roleErrors = restoreSingleUTIRoles(
                        uti: uti,
                        targetAll: priorHandler,
                        targetViewer: priorHandler,
                        targetEditor: priorHandler,
                        roleHandlersProvider: effectiveRoleRead,
                        setRoleHandlerProvider: effectiveRoleSet
                    ).errors
                    let postLive = effectiveRoleRead(uti)
                    let observedAll = postLive.all ?? effectiveCurrent(uti)
                    let stillSelf = isSelfApp(observedAll) || isSelfApp(postLive.viewer) || isSelfApp(postLive.editor)
                    let unobservable = (observedAll == nil && postLive.viewer == nil && postLive.editor == nil)
                    if !roleErrors.isEmpty || stillSelf || unobservable {
                        allOK = false
                    }
                    _ = effectiveSet
                }
            }
            return allOK ? .succeeded : .failed(stage: "reconcile-restore-failed", reason: .operationFailed)
        }

        switch lockOutcome {
        case .acquired(let result):
            return result
        case .lockBusy(let scope):
            let stage = (scope == .global) ? "reconcile-global-lock-busy" : "reconcile-lock-busy"
            return .failed(stage: stage, reason: .operationFailed)
        case .lockFailed(let scope):
            let stage = (scope == .global) ? "reconcile-global-lock-failed" : "reconcile-lock-failed"
            return .failed(stage: stage, reason: .operationFailed)
        }
    }

    static func reconcileEditorBaseline(
        from baselineURL: URL,
        currentEditorProvider: ((String) -> String?)? = nil,
        setEditorProvider: ((String, String) -> OSStatus)? = nil,
        roleHandlersProvider: ((String) -> EditorRoleHandlers)? = nil,
        setRoleHandlerProvider: ((String, LSRolesMask, String) -> OSStatus)? = nil
    ) -> Bool {
        reconcileEditorBaselineDetailed(
            from: baselineURL,
            currentEditorProvider: currentEditorProvider,
            setEditorProvider: setEditorProvider,
            roleHandlersProvider: roleHandlersProvider,
            setRoleHandlerProvider: setRoleHandlerProvider
        ) == .succeeded
    }

    static func repairCurrentApp(
        editors: [String: String]? = nil,
        editorRoles: [String: [String: String]]? = nil,
        deadlineUptime: TimeInterval? = nil
    ) -> QuickLookRepairResult {
        repair(
            appURL: Bundle.main.bundleURL,
            explicitEditors: editors,
            explicitEditorRoles: editorRoles,
            roleHandlersProvider: { currentRoleHandlers($0) },
            setRoleHandlerProvider: { setRoleHandler($0, role: $1, $2) },
            deadlineUptime: deadlineUptime
        )
    }
}

final class QuickLookRepairController {
    static let shared = QuickLookRepairController()
    static let downloadURL = URL(string: "https://github.com/xykong/flux-markdown/releases/latest")!
    private var running = false

    struct FailurePresentation {
        let incident: ErrorIncident
        let guidance: String?
        let recoveryTitle: String
        let recovery: () -> Void
    }

    static let extensionSettingsURL = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences")!

    static func failurePresentation(
        for result: QuickLookRepairResult,
        retry: @escaping () -> Void,
        openDownload: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        openExtensionSettings: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> FailurePresentation {
        let incident = ErrorFeedback.capture(
            .quickLook,
            error: result.primaryErrorCode,
            reason: result.failureReason,
            stage: result.failureStage,
            useCachedPreferences: true
        )
        if result.failureStage == "repair-ledger-lock-busy" {
            return FailurePresentation(
                incident: incident,
                guidance: "Another Quick Look repair is currently running or did not finish releasing its lock. Wait a moment and try again.",
                recoveryTitle: "Try Again",
                recovery: retry
            )
        }
        if result.failureStage == "repair-baseline-unrepresentable" {
            return FailurePresentation(
                incident: incident,
                guidance: "One of the current default Markdown app handlers could not be represented safely in the pre-repair recovery record. Check your default Markdown apps in Finder (Get Info > Open With) before retrying Quick Look repair.",
                recoveryTitle: "Repair Quick Look",
                recovery: retry
            )
        }
        if result.failureStage == "repair-baseline-ledger" || result.failureStage == "repair-ledger-lock" {
            return FailurePresentation(
                incident: incident,
                guidance: "FluxMarkdown could not save a pre-repair recovery record before modifying Quick Look settings. Check disk space and permissions in Application Support, then try again.",
                recoveryTitle: "Repair Quick Look",
                recovery: retry
            )
        }
        if result.failureStage == "repair-commit-ledger" {
            return FailurePresentation(
                incident: incident,
                guidance: "Quick Look settings were updated, but FluxMarkdown could not record repair completion on disk. Check disk space and permissions, then retry repairing Quick Look so settings are not reverted on next launch.",
                recoveryTitle: "Repair Quick Look",
                recovery: retry
            )
        }
        if result.failureStage == "repair-startup-recovery" {
            return FailurePresentation(
                incident: incident,
                guidance: "An earlier Quick Look repair did not finish cleanly and could not be automatically reconciled. Check System Settings > Login Items & Extensions > Quick Look and retry recovery.",
                recoveryTitle: "Retry Recovery",
                recovery: retry
            )
        }
        if result.failureStage == "repair-startup-recovery-divergent-election" {
            return FailurePresentation(
                incident: incident,
                guidance: "An earlier Quick Look repair did not finish cleanly, and the Quick Look extension is now explicitly disabled in System Settings. Keep your disabled setting to finish cleanup, or inspect System Settings.",
                recoveryTitle: "Keep Disabled Setting",
                recovery: retry
            )
        }
        if result.failureStage == "extension-enable-unconfirmed" {
            return FailurePresentation(
                incident: incident,
                guidance: "FluxMarkdown could not confirm that the installed Quick Look extension is enabled. Open System Settings > Login Items & Extensions > Quick Look or try repairing Quick Look again.",
                recoveryTitle: "Repair Quick Look",
                recovery: retry
            )
        }
        if result.failureStage == "extension-election-rollback" || result.failureStage == "extension-election-ledger-retire" {
            // Bind Extension Settings launch-failure recovery strictly to retrying Settings launch
            // (bounded to 1 retry before offering Copy Settings Link), NEVER re-running full repair (H12-18).
            let settingsStage = result.failureStage ?? "extension-election-rollback"
            func openSettings(allowRetry: Bool) {
                if !openExtensionSettings(extensionSettingsURL) {
                    let settingsFailure = ErrorFeedback.capture(.quickLook, reason: .operationFailed, stage: settingsStage, useCachedPreferences: true)
                    if allowRetry {
                        ErrorFeedback.present(
                            settingsFailure,
                            guidance: "Could not open Extension Settings. Try opening Extension Settings again, or open System Settings > Login Items & Extensions manually.",
                            recoveryTitle: "Open Extension Settings…",
                            recovery: { openSettings(allowRetry: false) }
                        )
                    } else {
                        ErrorFeedback.present(
                            settingsFailure,
                            guidance: "Could not open Extension Settings. Open System Settings > Login Items & Extensions manually.",
                            recoveryTitle: "Copy Settings Link",
                            recovery: {
                                SafePasteboard.copyLinkWithAlertFallback(extensionSettingsURL.absoluteString)
                            }
                        )
                    }
                }
            }
            let guidance: String
            if result.failureStage == "extension-election-ledger-retire" {
                guidance = "Quick Look repair restored the extension setting, but could not record that cleanup on disk. Inspect System Settings > Login Items & Extensions > Quick Look before retrying."
            } else if result.priorPluginElection == "disabled" {
                guidance = "Quick Look repair failed and could not restore your previous disabled Quick Look extension setting. Open Extension Settings to check or disable it."
            } else {
                guidance = "Quick Look repair failed and could not restore your previous default Quick Look extension setting. Open Extension Settings to check its status."
            }
            return FailurePresentation(
                incident: incident,
                guidance: guidance,
                recoveryTitle: "Open Extension Settings…",
                recovery: { openSettings(allowRetry: true) }
            )
        }
        if result.isBundleInvalid {
            return FailurePresentation(
                incident: incident,
                guidance: FailureKind.rendererResources.guidance,
                recoveryTitle: "Download Latest Version",
                recovery: {
                    if !openDownload(downloadURL) {
                        ErrorFeedback.present(ErrorFeedback.capture(.browser, useCachedPreferences: true), recoveryTitle: "Copy Link", recovery: {
                            SafePasteboard.copyLinkWithAlertFallback(downloadURL.absoluteString)
                        })
                    }
                }
            )
        }
        return FailurePresentation(
            incident: incident,
            guidance: nil,
            recoveryTitle: "Try Again",
            recovery: retry
        )
    }

    struct SuccessPresentation {
        let title: String
        let message: String
        let warningIncident: ErrorIncident?
    }

    static func successPresentation(for result: QuickLookRepairResult) -> SuccessPresentation {
        if result.warnings.isEmpty {
            let messageKey: String
            switch result.editorVerificationStatus {
            case .preserved:
                messageKey = "Try selecting the file in Finder and pressing Space. Your default editor was preserved."
            case .thirdPartyChanged:
                messageKey = "Try selecting the file in Finder and pressing Space. Another Markdown editor was selected while registration ran and was left unchanged."
            case .notChecked, .noPriorEditor, .unconfirmed:
                messageKey = "Try selecting the file in Finder and pressing Space."
            }
            return SuccessPresentation(
                title: NSLocalizedString("Quick Look registration repaired", comment: "QuickLook repair result"),
                message: NSLocalizedString(messageKey, comment: "QuickLook repair advice"),
                warningIncident: nil
            )
        }
        // Render EVERY distinct warning once (including simultaneous Spotlight + cache + editor warnings; H9-43).
        var parts: [String] = []
        if result.warnings.contains("launchservices-spotlight-scan") {
            parts.append(NSLocalizedString(
                "LaunchServices reported a Spotlight scan warning during registration. Try selecting a Markdown file in Finder and pressing Space, or test Quick Look now.",
                comment: "QuickLook repair Spotlight scan warning"
            ))
        }
        if result.warnings.contains(where: { $0.hasPrefix("cache-reset:") }) {
            parts.append(NSLocalizedString(
                "Registration completed, but resetting the Quick Look cache did not finish cleanly. Try selecting the file in Finder and pressing Space, or test Quick Look now.",
                comment: "QuickLook repair cache reset warning"
            ))
        }
        if result.warnings.contains("editor-preservation-unconfirmed") {
            parts.append(NSLocalizedString(
                "Default Markdown editor handlers could not be fully verified after registration. Check Open With in Finder if needed.",
                comment: "QuickLook repair unconfirmed editor warning"
            ))
        }
        if parts.isEmpty {
            parts.append(NSLocalizedString(
                "Registration completed with a non-fatal system warning. Try selecting the file in Finder and pressing Space, or test Quick Look now.",
                comment: "QuickLook repair generic warning"
            ))
        }
        let incident = ErrorFeedback.capture(
            .quickLook,
            error: result.primaryWarningErrorCode,
            reason: .operationFailed,
            stage: result.warningStage,
            useCachedPreferences: true
        )
        return SuccessPresentation(
            title: NSLocalizedString("Quick Look registration repaired with warnings", comment: "QuickLook repair warning result"),
            message: parts.joined(separator: "\n\n"),
            warningIncident: incident
        )
    }

    private let terminationLock = NSLock()
    private var repairWaiters: [(id: UUID, timer: DispatchSourceTimer, completion: (Bool) -> Void)] = []
    private var activeRepairOperations = 0
    private var startupRecoveryRunning = false

    /// True while EITHER a GUI Quick Look repair OR startup ledger reconciliation is mutating/restoring
    /// system registrations or preferences (H14-03, H15-10).
    var hasPendingRepair: Bool {
        terminationLock.lock()
        defer { terminationLock.unlock() }
        return activeRepairOperations > 0
    }

    /// Waits up to `timeout` seconds for any active GUI Quick Look repair or startup reconciliation
    /// to complete restoration and readback before allowing termination (H14-03, H15-10).
    func waitForPendingRepairAsync(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        terminationLock.lock()
        if activeRepairOperations == 0 {
            terminationLock.unlock()
            DispatchQueue.main.async { completion(true) }
            return
        }
        let waiterID = UUID()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + max(0.05, timeout))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.terminationLock.lock()
            let idx = self.repairWaiters.firstIndex { $0.id == waiterID }
            let removed = idx.map { self.repairWaiters.remove(at: $0) }
            self.terminationLock.unlock()
            removed?.timer.cancel()
            if let cb = removed?.completion {
                DispatchQueue.main.async { cb(false) }
            }
        }
        repairWaiters.append((id: waiterID, timer: timer, completion: completion))
        terminationLock.unlock()
        timer.resume()
    }

    private func markRepairStarted() {
        terminationLock.lock()
        activeRepairOperations += 1
        terminationLock.unlock()
    }

    private func markRepairFinished() {
        terminationLock.lock()
        activeRepairOperations = max(0, activeRepairOperations - 1)
        let shouldNotify = (activeRepairOperations == 0)
        let waiters = shouldNotify ? repairWaiters : []
        if shouldNotify {
            repairWaiters.removeAll()
        }
        terminationLock.unlock()
        for waiter in waiters {
            waiter.timer.cancel()
            DispatchQueue.main.async { waiter.completion(true) }
        }
    }

    /// Injectable startup reconciliation runner for deterministic testing of startup recovery
    /// failure surfacing and quit waiting (H15-10, H15-11, H-15).
    var startupReconcilerForTesting: (() -> Bool)?
    var startupReconcilerDetailedForTesting: ((Bool) -> QuickLookRegistration.StartupReconciliationOutcome)?

    /// Runs startup recovery for any interrupted GUI repair ledger, tracks it in quit waiting,
    /// and surfaces an actionable recovery error in the app if reconciliation fails (H15-10, H15-11, H-15).
    func runStartupReconciliation(
        acceptDivergentDisabledElection: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) {
        terminationLock.lock()
        if startupRecoveryRunning {
            terminationLock.unlock()
            return
        }
        startupRecoveryRunning = true
        activeRepairOperations += 1
        terminationLock.unlock()

        let reconcilerDetailed: () -> QuickLookRegistration.StartupReconciliationOutcome = {
            if let detailed = self.startupReconcilerDetailedForTesting {
                return detailed(acceptDivergentDisabledElection)
            }
            if let legacy = self.startupReconcilerForTesting {
                return legacy() ? .reconciled : .unresolved
            }
            return QuickLookRegistration.reconcileStartupGUILedgerDetailed(
                acceptDivergentDisabledElection: acceptDivergentDisabledElection
            )
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = reconcilerDetailed()
            let reconciled = (outcome == .reconciled)
            DispatchQueue.main.async {
                guard let self = self else {
                    completion?(reconciled)
                    return
                }
                self.terminationLock.lock()
                self.startupRecoveryRunning = false
                self.terminationLock.unlock()
                self.markRepairFinished()
                if outcome != .reconciled {
                    let errorCode = (outcome == .divergentDisabledElection)
                        ? "repair-startup-recovery-divergent-election"
                        : "repair-startup-recovery-unresolved"
                    let failureResult = QuickLookRepairResult(errors: [errorCode])
                    let presentation = Self.failurePresentation(for: failureResult, retry: { [weak self] in
                        self?.runStartupReconciliation(
                            acceptDivergentDisabledElection: outcome == .divergentDisabledElection
                        )
                    })
                    ErrorFeedback.present(
                        presentation.incident,
                        guidance: presentation.guidance,
                        recoveryTitle: presentation.recoveryTitle,
                        recovery: presentation.recovery
                    )
                }
                completion?(reconciled)
            }
        }
    }

    /// Injectable repair runner for deterministic GUI termination-deferral tests (H14-03).
    var repairRunnerForTesting: (() -> QuickLookRepairResult)?

    func show() {
        guard !running else { return }
        running = true
        markRepairStarted()
        let runRepair = repairRunnerForTesting ?? { QuickLookRegistration.repairCurrentApp() }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = runRepair()
            DispatchQueue.main.async {
                self.running = false
                self.markRepairFinished()
                if !result.succeeded {
                    // H-18: Route manual "Keep Disabled Setting" directly to startup reconciliation
                    // with explicit acceptance instead of re-entering `show()` in a failure loop.
                    let retryAction: () -> Void = (result.failureStage == "repair-startup-recovery-divergent-election")
                        ? { [weak self] in
                            self?.runStartupReconciliation(acceptDivergentDisabledElection: true)
                        }
                        : { self.show() }
                    let presentation = Self.failurePresentation(for: result, retry: retryAction)
                    ErrorFeedback.present(
                        presentation.incident,
                        guidance: presentation.guidance,
                        recoveryTitle: presentation.recoveryTitle,
                        recovery: presentation.recovery
                    )
                    return
                }
                guard !FeedbackPanelStyle.isRunningUnderXCTest else { return }
                let presentation = Self.successPresentation(for: result)
                let alert = NSAlert()
                alert.messageText = presentation.title
                alert.informativeText = presentation.message
                alert.addButton(withTitle: NSLocalizedString("Test Quick Look", comment: "QuickLook self-test"))
                if let warningIncident = presentation.warningIncident {
                    let draft = IncidentDraft(warningIncident)
                    alert.accessoryView = IncidentFeedbackControls(draft: draft)
                    alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
                    alert.addButton(withTitle: NSLocalizedString("Close", comment: "Close"))
                    let response = alert.runModal()
                    if response == .alertFirstButtonReturn {
                        NotificationCenter.default.post(name: Notification.Name("FluxMarkdown.TestQuickLook"), object: nil)
                    } else if response == .alertSecondButtonReturn {
                        ErrorFeedback.report(draft, failure: { ErrorFeedback.showDraft($0, failed: true) })
                    }
                } else {
                    alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Cancel"))
                    if alert.runModal() == .alertFirstButtonReturn {
                        NotificationCenter.default.post(name: Notification.Name("FluxMarkdown.TestQuickLook"), object: nil)
                    }
                }
            }
        }
    }
}
