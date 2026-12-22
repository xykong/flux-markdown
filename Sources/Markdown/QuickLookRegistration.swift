import Foundation
import CoreServices
import AppKit

struct RegistrationCommandResult {
    let status: Int32
    let output: String
}

/// Strictly parses mutually exclusive CLI operating modes before any side effects occur,
/// supporting `--` to terminate options so filenames matching flags cannot trigger repair modes.
enum CLIArgumentMode: Equatable {
    case gui
    case registerOnly
    case defaultMDState
    case repairQuickLook(editorStateJSON: String?)
    case quickLookDiagnostics
    case quickLookSelfTest(probeToken: UUID)
    case exportPDF(inputPath: String, outputPath: String?)
    case invalid(message: String, mode: String? = nil)
}

enum CLIArgumentRouter {
    private static let knownModes: Set<String> = [
        "--default-md-state",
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
        // - any other leading `--...` long option is rejected instead of silently launching GUI
        guard knownModes.contains(first) else {
            if first == "--" {
                return .gui
            }
            if first == "--editor-state" || first == "--probe-token" {
                return .invalid(message: "Option \(first) requires a mode flag")
            }
            if first.hasPrefix("--") {
                return .invalid(message: "Unknown option: \(first)")
            }
            return .gui
        }

        let rest = Array(filtered.dropFirst())
        switch first {
        case "--default-md-state":
            guard rest.isEmpty else { return .invalid(message: "Unexpected arguments for --default-md-state", mode: first) }
            return .defaultMDState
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
        if entry == "preview-order-readback-failed" {
            return CocoaError(.fileReadCorruptFile)
        }
        if entry == "preview-order-unconfirmed" || entry == "preview-order-ledger-failed"
            || entry == "extension-election-ledger-failed"
            || entry == "extension-election-ledger-retire-failed"
            || entry == "extension-election-rollback-failed" {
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
            let entries = handlers.filter { ($0["LSHandlerContentType"] as? String) == type }
            let explicitSelf = entries.contains {
                ($0["LSHandlerRoleAll"] as? String)?.caseInsensitiveCompare(appIdentifier) == .orderedSame
            }
            let roles = entries.flatMap { entry in
                ["LSHandlerRoleAll", "LSHandlerRoleViewer", "LSHandlerRoleEditor", "LSHandlerRoleShell"].compactMap { entry[$0] }
            }
            if explicitSelf && roles.allSatisfy({ ($0 as? String)?.caseInsensitiveCompare(appIdentifier) == .orderedSame }) {
                state[type] = appIdentifier
            } else if let value = current(type) {
                state[type] = value
            }
        }
        return state
    }

    static func validEditorState(_ state: [String: String]) -> Bool {
        state.allSatisfy { types.contains($0.key) && $0.value.utf8.count <= 128 &&
            $0.value.range(of: "^[A-Za-z0-9_-]+(\\.[A-Za-z0-9_-]+)+$", options: .regularExpression) != nil }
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
                    var saturated = false
                    lock.lock()
                    let remaining = max(0, maxOutputBytes - buffer.count)
                    if remaining > 0 {
                        buffer.append(temp, count: min(n, remaining))
                    }
                    saturated = buffer.count >= maxOutputBytes
                    lock.unlock()
                    if saturated {
                        readSource.cancel()
                        return
                    }
                } else if n == 0 {
                    readSource.cancel()
                    return
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    if errno == EINTR { continue }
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
        lock.unlock()

        let status: Int32 = wasTimedOut ? -15 : process.terminationStatus
        return RegistrationCommandResult(status: status, output: String(decoding: finalData, as: UTF8.self))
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
        // Never downgrade a timeout (-15) or launch failure (-1) to a warning (H5-14).
        guard command.status > 0 else { return false }
        let nonEmptyLines = command.output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !nonEmptyLines.isEmpty else { return false }
        let exactCodePattern = #"(?<![0-9])-10822(?![0-9])"#
        let fatalTokens = ["permission denied", "operation not permitted", "access denied", "not permitted", "cannot open", "corrupt"]
        let saw10822 = nonEmptyLines.contains {
            $0.range(of: exactCodePattern, options: .regularExpression) != nil
        }
        guard saw10822 else { return false }
        // Reject mixed failure output where an unrelated error line accompanied -10822 (H9-22).
        return nonEmptyLines.allSatisfy { line in
            let lower = line.lowercased()
            if fatalTokens.contains(where: { lower.contains($0) }) { return false }
            if line.range(of: exactCodePattern, options: .regularExpression) != nil {
                return true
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
                       runner: Runner = run,
                       restore: ([String: String]) -> [String] = { restoreEditors($0) }) -> QuickLookRepairResult {
        repair(appURL: appURL, editors: editors, orderState: order.isEmpty ? .absent : .valid(order), runner: runner, restore: restore)
    }

    static func repair(appURL: URL, editors: [String: String], orderState: SavedOrderState,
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
                    verifyAmbiguousLSReadback: false
                )
            }
        }
    }

    /// Test override for the durable GUI repair ledger path so XCTest never writes to live App Support (H14-03).
    static var defaultLedgerURLForTesting: URL? = nil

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

    /// Reconciles a durable GUI Quick Look repair ledger left behind by an interrupted or force-quit
    /// repair. Always re-reads live system values before undoing any recorded change so later user
    /// choices survive untouched (H14-03).
    @discardableResult
    static func reconcileInterruptedGUILedger(
        at ledgerURL: URL? = nil,
        runner: Runner = run,
        currentEditorProvider: (String) -> String? = currentEditor,
        setEditorProvider: (String, String) -> OSStatus = setEditor,
        orderSnapshotProvider: () -> OrderPreferencesSnapshot = { currentOrderPreferencesSnapshot() },
        expectedExtensionURL: URL? = nil
    ) -> Bool {
        let targetURL = ledgerURL ?? resolvedDefaultGUILedgerURL()
        guard FileManager.default.fileExists(atPath: targetURL.path),
              let data = try? Data(contentsOf: targetURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }
        let appIdentifier = "com.xykong.Markdown"
        func isSelfApp(_ value: String?) -> Bool {
            value?.caseInsensitiveCompare(appIdentifier) == .orderedSame
        }

        var allReconciled = true

        // 1. Interrupted after `lsregister -f` before editor restore completed:
        //    only restore UTIs that are STILL hijacked to FluxMarkdown (preserve later user choices).
        if (json["editorsRestored"] as? Bool) == false,
           let preEditors = json["preEditors"] as? [String: String] {
            for (uti, priorHandler) in preEditors where types.contains(uti) && !isSelfApp(priorHandler) {
                let live = currentEditorProvider(uti)
                guard isSelfApp(live) else { continue }
                let st = setEditorProvider(uti, priorHandler)
                if st != noErr {
                    allReconciled = false
                }
            }
        }

        // 2. Interrupted after writing `displayOrder` before `userHasOrdered` completed:
        //    only roll back if live `displayOrder` still matches what we wrote.
        let wroteOrder = (json["wroteDisplayOrder"] as? Bool) == true
        let wroteFlag = (json["wroteUserHasOrdered"] as? Bool) == true
        if wroteOrder && !wroteFlag,
           let writtenOrder = json["writtenDisplayOrder"] as? [String] {
            let preferences = "com.apple.preferences.extensions.QuickLook"
            let liveOrder = orderSnapshotProvider().displayOrder
            switch liveOrder {
            case .valid(let current) where current == writtenOrder:
                let hasPre = (json["hasPreDisplayOrder"] as? Bool) == true
                let preOrder = json["preDisplayOrder"] as? [String] ?? []
                let cmd: RegistrationCommandResult
                if hasPre {
                    cmd = runner("/usr/bin/defaults", ["write", preferences, "displayOrder", "-array"] + preOrder)
                } else {
                    cmd = runner("/usr/bin/defaults", ["delete", preferences, "displayOrder"])
                }
                if cmd.status != 0 {
                    allReconciled = false
                }
            case .unreadable:
                allReconciled = false
            case .valid, .absent:
                // User or system already changed `displayOrder`; preserve current choice.
                break
            }
        }

        // 3. Pending plugin election rollback from an interrupted run:
        if (json["wrotePluginElection"] as? Bool) == true,
           (json["pluginElectionRollbackState"] as? String) == "pending",
           let priorElection = json["priorPluginElection"] as? String,
           priorElection == "disabled" || priorElection == "default" || priorElection == "absent" {
            let query = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
            if query.status != 0 {
                allReconciled = false
            } else {
                let isStillEnabled: Bool = {
                    if let ext = expectedExtensionURL {
                        let summary = registrationSummary(query.output, expectedExtension: ext)
                        return summary["installedCopyEnabled"] == "true"
                    }
                    return query.output.split(separator: "\n").contains {
                        $0.contains(identifier) && $0.trimmingCharacters(in: .whitespaces).hasPrefix("+")
                    }
                }()
                if isStillEnabled {
                    let targetMode = (priorElection == "disabled") ? "ignore" : "default"
                    let rollbackCmd = runner("/usr/bin/pluginkit", ["-e", targetMode, "-i", identifier])
                    if rollbackCmd.status != 0 {
                        allReconciled = false
                    }
                }
            }
        }

        if allReconciled {
            try? FileManager.default.removeItem(at: targetURL)
        }
        return allReconciled
    }

    /// Full Quick Look registration repair with per-role editor preservation, zero mutations on
    /// pre-registration signature failure, editor restoration BEFORE Quick Look preference writes,
    /// fresh pre-write read of `userHasOrdered`, positive readback on ambiguous `lsregister` exit,
    /// and readback-verified conditional rollback (H6-02..H9-02, H9-20..H9-22, B9-21, B9-22).
    static func repair(
        appURL: URL,
        explicitEditors: [String: String]? = nil,
        captureEditors: () -> [String: String] = { editorState() },
        currentEditorProvider: (String) -> String? = currentEditor,
        setEditorProvider: (String, String) -> OSStatus = setEditor,
        orderSnapshotProvider: () -> OrderPreferencesSnapshot = { currentOrderPreferencesSnapshot() },
        runner: Runner = run,
        restore: (([String: String]) -> [String])? = nil,
        preserveConcurrentExplicitEditors: Bool = true,
        roleHandlersProvider: ((String) -> EditorRoleHandlers)? = nil,
        setRoleHandlerProvider: ((String, LSRolesMask, String) -> OSStatus)? = nil,
        verifyAmbiguousLSReadback: Bool = true
    ) -> QuickLookRepairResult {
        var result = QuickLookRepairResult()
        let extensionURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let appIdentifier = "com.xykong.Markdown"
        if let explicitEditors, !validEditorState(explicitEditors) {
            result.errors.append("invalid-app-or-editor-state"); return result
        }
        guard appURL.isFileURL, appURL.pathExtension == "app",
              FileManager.default.fileExists(atPath: extensionURL.path) else {
            result.errors.append("invalid-app-or-editor-state"); return result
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
        let sigCmd = runner("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        if sigCmd.status != 0 {
            result.errors.append("signature:\(sigCmd.status)")
            return result
        }

        // Capture live editors (and optional role-specific viewer/editor handlers) right BEFORE
        // `lsregister` so unlisted Markdown UTIs and split roles are tracked accurately (H8-10, H9-02).
        // For ordinary GUI repair when `roleHandlersProvider` is supplied, derive the baseline from
        // the SAME latest coherent role snapshot so a handler switch between two pre-registration reads
        // can never restore an older app A over a newer choice B (H13-19).
        var preRegisterRoles: [String: EditorRoleHandlers] = [:]
        let preRegisterBaseline: [String: String]
        if let roleHandlersProvider {
            let legacyCaptured = (explicitEditors != nil) ? captureEditors() : [:]
            var coherentBaseline = legacyCaptured
            for type in types {
                let roles = roleHandlersProvider(type)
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

        let envLedgerPath = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
        let defaultGUILedgerURL = resolvedDefaultGUILedgerURL()
        let effectiveLedgerPath: String? = (envLedgerPath != nil && !envLedgerPath!.isEmpty)
            ? envLedgerPath
            : ((explicitEditors == nil || defaultLedgerURLForTesting != nil) ? defaultGUILedgerURL.path : nil)
        let ownsDefaultGUILedger = (envLedgerPath == nil || envLedgerPath!.isEmpty) && (effectiveLedgerPath != nil)
        var priorPluginElection: String = "unknown"
        var ledgerPluginElectionWritten = false
        /// Explicitly distinguishes `"unknown"` (unreadable / never verified), `"pending"` (enabled from disabled,
        /// rollback still required on failure), `"retired"` (verified restored or never needed), and `"not-needed"` (H11-28).
        var pluginElectionRollbackState: String = "unknown"
        var ledgerPriorOrder: [String]? = nil
        var ledgerPriorFlag: Bool? = nil
        var ledgerTargetOrder: [String] = []
        var ledgerOrderWritten = false
        var ledgerFlagWritten = false
        var ledgerEditorsRestored = false

        func writeUnifiedChangeLedger() -> Bool {
            guard let effectiveLedgerPath, !effectiveLedgerPath.isEmpty else { return true }
            let targetURL = URL(fileURLWithPath: effectiveLedgerPath)
            var payload: [String: Any] = [
                "editorsRestored": ledgerEditorsRestored,
                "preEditors": preRegisterBaseline,
                "hasPreDisplayOrder": ledgerPriorOrder != nil,
                "hasPreUserHasOrdered": ledgerPriorFlag != nil,
                "wroteDisplayOrder": ledgerOrderWritten,
                "wroteUserHasOrdered": ledgerFlagWritten,
                "priorPluginElection": priorPluginElection,
                "wrotePluginElection": ledgerPluginElectionWritten,
                "pluginElectionRollbackState": pluginElectionRollbackState,
            ]
            if let ledgerPriorOrder { payload["preDisplayOrder"] = ledgerPriorOrder }
            if let ledgerPriorFlag { payload["preUserHasOrdered"] = ledgerPriorFlag }
            if ledgerOrderWritten { payload["writtenDisplayOrder"] = ledgerTargetOrder }
            if ledgerFlagWritten { payload["writtenUserHasOrdered"] = true }
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
                return false
            }
            if ownsDefaultGUILedger {
                try? FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            return (try? data.write(to: targetURL, options: .atomic)) != nil
        }

        defer {
            // Retire the app-owned durable GUI repair ledger once repair settles cleanly with
            // no pending rollback state; preserve it on interrupted or pending-rollback exit (H14-03).
            if ownsDefaultGUILedger,
               let effectiveLedgerPath,
               ledgerEditorsRestored,
               pluginElectionRollbackState != "pending",
               result.errors.isEmpty {
                try? FileManager.default.removeItem(atPath: effectiveLedgerPath)
            }
        }

        // Persist pre-mutation editor baseline BEFORE `lsregister -f` so an interrupted GUI repair
        // can safely recover hijacked handlers on next launch without overwriting later user choices (H14-03).
        if ownsDefaultGUILedger {
            _ = writeUnifiedChangeLedger()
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
        var explicitSelfTypes: Set<String> = []
        var effectiveVerificationRoles: [String: EditorRoleHandlers] = [:]

        func resolvedRoleTargets(for type: String, targets: [String: String]) -> EditorRoleHandlers {
            if explicitSelfTypes.contains(type) {
                return EditorRoleHandlers(all: appIdentifier, viewer: appIdentifier, editor: appIdentifier)
            }
            let pre = preRegisterRoles[type] ?? EditorRoleHandlers(all: targets[type], viewer: nil, editor: nil)
            // For ordinary GUI repair (`explicitEditors == nil`), prefer the latest coherent `pre.all`
            // snapshot over any earlier baseline dictionary so `.all` agrees with viewer/editor (H13-19).
            let targetAll = (explicitEditors == nil) ? (pre.all ?? targets[type]) : (targets[type] ?? pre.all)
            // For ordinary GUI repairs (`explicitEditors == nil`), preserve EVERY pre-registration
            // per-role handler verbatim—including a deliberate self viewer in a split triple (H11-27).
            // Only substitute `targetAll` over a self role during an explicit upgrade snapshot without
            // a distinct split role choice (H10-27).
            let hasExplicitUpgradeSnapshot = (explicitEditors != nil)
            let hasPreSplitChoice = (pre.viewer != nil && pre.editor != nil && !sameApp(pre.viewer, pre.editor))
            let targetViewer: String?
            if let v = pre.viewer {
                if isSelfApp(v) && hasExplicitUpgradeSnapshot && !hasPreSplitChoice {
                    targetViewer = targetAll
                } else {
                    targetViewer = v
                }
            } else {
                targetViewer = targetAll
            }
            let targetEditor: String?
            if let e = pre.editor {
                if isSelfApp(e) && hasExplicitUpgradeSnapshot && !hasPreSplitChoice {
                    targetEditor = targetAll
                } else {
                    targetEditor = e
                }
            } else {
                targetEditor = targetAll
            }
            return EditorRoleHandlers(all: targetAll, viewer: targetViewer, editor: targetEditor)
        }

        func performConditionalAllRestore(_ targets: [String: String]) -> [String] {
            for type in types {
                let targetAll = explicitSelfTypes.contains(type) ? appIdentifier : (targets[type] ?? preRegisterBaseline[type])
                effectiveVerificationRoles[type] = EditorRoleHandlers(all: targetAll, viewer: nil, editor: nil)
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

        func performRoleAwareRestore(targets: [String: String]) -> [String] {
            guard let roleHandlersProvider else {
                return performConditionalAllRestore(targets)
            }
            guard let setRoleHandlerProvider else {
                // Without an injected role setter (e.g. unit tests mocking `roleHandlersProvider`),
                // NEVER call the real system LaunchServices setter; only restore `.all` when no
                // distinct roles would be clobbered, otherwise let verification report unconfirmed.
                var errors: [String] = []
                for type in types {
                    let effective = resolvedRoleTargets(for: type, targets: targets)
                    effectiveVerificationRoles[type] = effective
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
            for type in types {
                let effective = resolvedRoleTargets(for: type, targets: targets)
                effectiveVerificationRoles[type] = effective
                let targetAll = effective.all
                let targetViewer = effective.viewer
                let targetEditor = effective.editor
                let live = roleHandlersProvider(type)

                // Detect distinct viewer/editor roles, any target disagreeing with `.all`, or a concurrent
                // distinct third-party editor/viewer so `.all` is only written when every known target agrees (H9-02, H13-19).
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
                    let st = setRoleHandlerProvider(type, .all, priorAll)
                    wroteHandlersByType[type, default: []].insert(priorAll.lowercased())
                    if st != noErr {
                        errors.append("editor-restore:\(st)")
                    } else {
                        let verify = roleHandlersProvider(type)
                        if !sameApp(verify.all, priorAll) {
                            errors.append("editor-restore-unconfirmed")
                        }
                    }
                    continue
                }

                // Split roles (e.g., viewer = A, editor = B): restore ONLY hijacked specific roles so
                // writing `.all = A` can never clobber distinct editor B (H9-02). Re-read the live role
                // handler immediately before EACH setter so a concurrent third-party switch (e.g. editor -> C)
                // made while restoring viewer is never overwritten by stale B (H10-25).
                let roleTargets: [(LSRolesMask, String?)] = [
                    (.viewer, targetViewer),
                    (.editor, targetEditor),
                ]
                for (role, expected) in roleTargets {
                    guard let expected, !isSelfApp(expected) else { continue }
                    let freshLive = roleHandlersProvider(type)
                    let current = (role == .viewer) ? freshLive.viewer : freshLive.editor
                    // Skip any concurrent third-party selection or unknown/nil handler unless `.all` itself is FluxMarkdown.
                    let roleHijacked = isSelfApp(current) || (current == nil && isSelfApp(freshLive.all))
                    guard roleHijacked else { continue }
                    let st = setRoleHandlerProvider(type, role, expected)
                    wroteHandlersByType[type, default: []].insert(expected.lowercased())
                    if st != noErr {
                        errors.append("editor-restore:\(st)")
                    } else {
                        let verify = roleHandlersProvider(type)
                        let verifiedRole = (role == .viewer) ? verify.viewer : verify.editor
                        if !sameApp(verifiedRole, expected) {
                            errors.append("editor-restore-unconfirmed")
                        }
                    }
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
                    let preRoles = preRegisterRoles[type]
                    let hasDistinctPreSplit = preRoles.map { r in
                        if let v = r.viewer, let e = r.editor, !sameApp(v, e) { return true }
                        return false
                    } ?? false
                    if isSelfApp(savedEditor) && !hasDistinctPreSplit {
                        // Preserve unambiguous explicit-self selection across the uninstall/upgrade
                        // gap instead of writing a temporary LaunchServices fallback handler back (H10-24).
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
        ledgerEditorsRestored = !result.errors.contains { $0.hasPrefix("editor-restore") }
        if ownsDefaultGUILedger {
            _ = writeUnifiedChangeLedger()
        }

        func matchesExpectedPluginIdentifier(_ line: Substring) -> Bool {
            guard let range = line.range(of: identifier) else { return false }
            let after = range.upperBound
            if after == line.endIndex { return true }
            let ch = line[after]
            return ch == "(" || ch == "\t" || ch == " "
        }

        func parsePluginElection(_ output: String) -> String {
            let expectedStd = extensionURL.standardizedFileURL.path
            let expectedCanonical = extensionURL.resolvingSymlinksInPath().standardizedFileURL.path
            let entries = output.split(separator: "\n").filter { matchesExpectedPluginIdentifier($0) }
            guard !entries.isEmpty else { return "absent" }
            // Match ONLY exact canonical path (same rule as `registrationSummary`) so backup copies on
            // other volumes whose path contains our path as a suffix never pollute election state (H12-15).
            let exact = entries.filter { line in
                guard let rawPath = Self.extractedPluginKitPath(from: line) else { return false }
                let candidateURL = URL(fileURLWithPath: rawPath)
                let candidateStd = candidateURL.standardizedFileURL.path
                let candidateCanonical = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
                return candidateStd == expectedStd || candidateCanonical == expectedCanonical
            }
            guard !exact.isEmpty else { return "unmatched" }
            let hasDisabled = exact.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("-") }
            let hasEnabled = exact.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("+") }
            let hasDefault = exact.contains {
                let trimmed = $0.trimmingCharacters(in: .whitespaces)
                return !trimmed.hasPrefix("+") && !trimmed.hasPrefix("-")
            }
            let distinctStates = (hasDisabled ? 1 : 0) + (hasEnabled ? 1 : 0) + (hasDefault ? 1 : 0)
            if distinctStates > 1 { return "ambiguous" }
            if hasDisabled { return "disabled" }
            if hasEnabled { return "enabled" }
            return "default"
        }

        if result.errors.isEmpty {
            let addCmd = runner("/usr/bin/pluginkit", ["-a", extensionURL.path])
            if addCmd.status != 0 {
                result.errors.append("extension-add:\(addCmd.status)")
            } else {
                // Require a reliable pre-election read BEFORE changing election so a timed-out/unreadable
                // query can never enable a disabled extension with rollback disabled (H11-28).
                // Perform bounded re-queries when `-m` briefly returns `absent` after `-a` (registration lag),
                // and record a reversible pending transition if it remains `absent` so rollback never skips it (H13-21).
                var priorCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
                if priorCmd.status == 0 {
                    priorPluginElection = parsePluginElection(priorCmd.output)
                    if priorPluginElection == "absent" {
                        for _ in 0..<2 {
                            let retryCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
                            priorCmd = retryCmd
                            guard retryCmd.status == 0 else { break }
                            priorPluginElection = parsePluginElection(retryCmd.output)
                            if priorPluginElection != "absent" { break }
                        }
                    }
                }
                if priorCmd.status != 0 {
                    priorPluginElection = "unknown"
                    pluginElectionRollbackState = "unknown"
                    result.errors.append("extension-election-read:\(priorCmd.status)")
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
                            let enableCmd = runner("/usr/bin/pluginkit", ["-e", "use", "-i", identifier])
                            if enableCmd.status != 0 {
                                result.errors.append("extension-enable:\(enableCmd.status)")
                            } else {
                                // Require bounded exact-path post-enable readback confirming a unique
                                // `enabled` (+) election before claiming success (H14-04).
                                var postState = "absent"
                                var postStatus: Int32 = 0
                                for _ in 0..<3 {
                                    let postCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
                                    postStatus = postCmd.status
                                    guard postCmd.status == 0 else {
                                        postState = "read-failed"
                                        break
                                    }
                                    postState = parsePluginElection(postCmd.output)
                                    if postState == "enabled" { break }
                                    if postState != "absent" { break }
                                }
                                if postStatus != 0 || postState != "enabled" {
                                    result.errors.append("extension-enable-unconfirmed:\(postState)")
                                }
                            }
                        }
                    }
                }
            }
            // When `lsregister` exited non-zero with an ambiguous Spotlight warning, require positive
            // `pluginkit` unique exact-path `enabled` readback before declaring registration succeeded (H9-22, H14-04).
            if result.errors.isEmpty && hadAmbiguousLSWarning && verifyAmbiguousLSReadback {
                let verifyCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
                if verifyCmd.status != 0 || parsePluginElection(verifyCmd.output) != "enabled" {
                    result.errors.append("launchservices:\(lsCmd.status)")
                }
            }
        }

        if result.errors.isEmpty {
            // Re-read LIVE Quick Look preferences right before writing so concurrent user edits
            // made during codesign/lsregister/pluginkit are preserved (H6-02, H6-03).
            let preferences = "com.apple.preferences.extensions.QuickLook"
            let beforeOrder = orderSnapshotProvider().displayOrder
            switch beforeOrder {
            case .unreadable:
                result.errors.append("preview-order:unreadable")
            default:
                let priorOrder: [String]? = {
                    if case .valid(let items) = beforeOrder { return items }
                    return nil
                }()
                ledgerPriorOrder = priorOrder
                // Freeze `priorFlag` ONLY immediately before writing `userHasOrdered` so concurrent
                // updates made during the `displayOrder` write are never overwritten on rollback (B9-22).
                var priorFlag: Bool? = nil
                let targetOrder = [identifier] + (priorOrder ?? []).filter { $0 != identifier }
                ledgerTargetOrder = targetOrder
                func writeChangeLedger() -> Bool {
                    ledgerPriorFlag = priorFlag
                    return writeUnifiedChangeLedger()
                }

                func rollbackDisplayOrderIfStillWritten() -> String? {
                    let live = orderSnapshotProvider().displayOrder
                    switch live {
                    case .unreadable:
                        return "preview-order-readback-failed"
                    case .valid(let current) where current == targetOrder:
                        let rb: RegistrationCommandResult
                        if let prior = priorOrder {
                            rb = runner("/usr/bin/defaults", ["write", preferences, "displayOrder", "-array"] + prior)
                        } else {
                            rb = runner("/usr/bin/defaults", ["delete", preferences, "displayOrder"])
                        }
                        guard rb.status == 0 else {
                            return "preview-order-rollback:\(rb.status)"
                        }
                        let verified = orderSnapshotProvider().displayOrder
                        let expected: SavedOrderState = priorOrder.map { .valid($0) } ?? .absent
                        guard verified == expected else { return "preview-order-readback-failed" }
                        // Atomically retire `wroteDisplayOrder` after verified rollback so the installer
                        // never rolls back displayOrder a second time over a later user change (H10-26).
                        ledgerOrderWritten = false
                        return writeChangeLedger() ? nil : "preview-order-ledger-failed"
                    default:
                        // Key was never written or already changed by user: retire our write intent cleanly (H10-26).
                        if ledgerOrderWritten {
                            ledgerOrderWritten = false
                            if !writeChangeLedger() { return "preview-order-ledger-failed" }
                        }
                        return nil
                    }
                }

                func rollbackUserHasOrderedIfStillWritten() -> String? {
                    guard ledgerFlagWritten else { return nil }
                    let live = orderSnapshotProvider().userHasOrdered
                    switch live {
                    case .unreadable:
                        return "preview-order-readback-failed"
                    case .valid(true):
                        if priorFlag == true {
                            ledgerFlagWritten = false
                            return writeChangeLedger() ? nil : "preview-order-ledger-failed"
                        }
                        let rb: RegistrationCommandResult
                        if let prior = priorFlag {
                            rb = runner("/usr/bin/defaults", ["write", preferences, "userHasOrdered", "-bool", prior ? "true" : "false"])
                        } else {
                            rb = runner("/usr/bin/defaults", ["delete", preferences, "userHasOrdered"])
                        }
                        guard rb.status == 0 else {
                            return "preview-order-rollback:\(rb.status)"
                        }
                        let verified = orderSnapshotProvider().userHasOrdered
                        let expected: SavedBoolState = priorFlag.map { .valid($0) } ?? .absent
                        guard verified == expected else { return "preview-order-readback-failed" }
                        // Atomically retire `wroteUserHasOrdered` after verified rollback so the installer
                        // never rolls back a subsequent user choice to set userHasOrdered=true (H10-26).
                        ledgerFlagWritten = false
                        return writeChangeLedger() ? nil : "preview-order-ledger-failed"
                    default:
                        ledgerFlagWritten = false
                        return writeChangeLedger() ? nil : "preview-order-ledger-failed"
                    }
                }

                ledgerOrderWritten = true
                guard writeChangeLedger() else {
                    // Reset in-memory ownership bit immediately when intent write fails so later
                    // ledger rewrites (e.g. election rollback) never claim a write we never performed (H13-20).
                    ledgerOrderWritten = false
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
                        ledgerFlagWritten = false
                        _ = writeChangeLedger()
                    case .absent, .valid(false):
                        if case .valid(let f) = liveFlagBeforeWrite { priorFlag = f } else { priorFlag = nil }
                        ledgerFlagWritten = true
                        guard writeChangeLedger() else {
                            // Reset in-memory ownership bit BEFORE rolling back displayOrder so the
                            // subsequent ledger write never publishes an unperformed userHasOrdered claim (H13-20).
                            ledgerFlagWritten = false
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
                        }
                    }

                    if flagStepSucceeded {
                        let verifiedAfter = orderSnapshotProvider()
                        if verifiedAfter.displayOrder == .unreadable || verifiedAfter.userHasOrdered == .unreadable {
                            result.errors.append("preview-order-readback-failed")
                            if let flagRbError = rollbackUserHasOrderedIfStillWritten(),
                               flagRbError != "preview-order-readback-failed" {
                                result.errors.append(flagRbError)
                            }
                            if let orderRbError = rollbackDisplayOrderIfStillWritten(),
                               orderRbError != "preview-order-readback-failed" {
                                result.errors.append(orderRbError)
                            }
                        } else if verifiedAfter.displayOrder != .valid(targetOrder) || verifiedAfter.userHasOrdered != .valid(true) {
                            result.errors.append("preview-order-unconfirmed")
                            // Immediately retire ownership of any field that already diverged externally on
                            // readable verification and persist the corrected ledger so a later edit back to
                            // targetOrder / true can never trigger an unintended installer rollback (H12-17).
                            var retiredDivergedOwnership = false
                            if verifiedAfter.userHasOrdered != .valid(true), ledgerFlagWritten {
                                ledgerFlagWritten = false
                                retiredDivergedOwnership = true
                            }
                            if verifiedAfter.displayOrder != .valid(targetOrder), ledgerOrderWritten {
                                ledgerOrderWritten = false
                                retiredDivergedOwnership = true
                            }
                            if retiredDivergedOwnership && !writeChangeLedger() {
                                result.errors.append("preview-order-ledger-failed")
                            }
                            // Re-read and roll back ONLY fields still owned by this repair attempt.
                            if ledgerFlagWritten {
                                if let flagRbError = rollbackUserHasOrderedIfStillWritten() {
                                    result.errors.append(flagRbError)
                                }
                            }
                            if ledgerOrderWritten {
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

        // If repair failed AFTER we transitioned an implicit default, absent, or disabled Quick Look
        // extension to an explicit `+` election, conditionally undo that transition, verify readback,
        // and surface failed durable ledger retirement distinctly from verified system rollback (B10-16, B12-07, H13-21, H13-22).
        if !result.errors.isEmpty && ledgerPluginElectionWritten && (priorPluginElection == "disabled" || priorPluginElection == "default" || priorPluginElection == "absent") {
            let targetState = priorPluginElection
            let undoFlag = (targetState == "disabled") ? "ignore" : "default"
            func matchesTarget(_ state: String) -> Bool {
                if targetState == "default" || targetState == "absent" {
                    return state == "default" || state == "absent"
                }
                return state == targetState
            }
            func retireElectionLedgerOrReportFailure() {
                ledgerPluginElectionWritten = false
                pluginElectionRollbackState = "retired"
                if !writeUnifiedChangeLedger() {
                    pluginElectionRollbackState = "retired-ledger-failed"
                    result.errors.append("extension-election-ledger-retire-failed")
                }
            }
            let liveCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
            if liveCmd.status != 0 {
                pluginElectionRollbackState = "pending"
                _ = writeUnifiedChangeLedger()
                result.errors.append("extension-election-rollback-failed")
            } else {
                let liveState = parsePluginElection(liveCmd.output)
                if matchesTarget(liveState) {
                    retireElectionLedgerOrReportFailure()
                } else if liveState == "enabled" {
                    let undoCmd = runner("/usr/bin/pluginkit", ["-e", undoFlag, "-i", identifier])
                    let verifyCmd = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
                    if undoCmd.status == 0 && verifyCmd.status == 0 && matchesTarget(parsePluginElection(verifyCmd.output)) {
                        retireElectionLedgerOrReportFailure()
                    } else {
                        pluginElectionRollbackState = "pending"
                        _ = writeUnifiedChangeLedger()
                        result.errors.append("extension-election-rollback-failed")
                    }
                } else if liveState == "unmatched" || liveState == "ambiguous" {
                    // Unrelated or conflicting records must never retire a pending election rollback (H12-15).
                    pluginElectionRollbackState = "pending"
                    _ = writeUnifiedChangeLedger()
                    result.errors.append("extension-election-rollback-failed")
                } else {
                    retireElectionLedgerOrReportFailure()
                }
            }
        }

        // Verify post-registration editor preservation honestly across EVERY known expected role
        // INCLUDING explicit/split self roles so a changed self viewer or absent self handler never
        // reports `.preserved` or `.noPriorEditor` (H8-12, H9-02, H10-24, H10-27, H12-16).
        if result.succeeded {
            var checkedPriorRoles = 0
            var unconfirmed = false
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
                    if actual == nil || isSelfApp(actual) {
                        unconfirmed = true
                    } else if !sameApp(actual, expected) {
                        // If a distinct role changed to an identifier WE wrote for another role (e.g. B -> A),
                        // treat that as unconfirmed/clobbered rather than preserved (H9-02).
                        if let afterLower = actual?.lowercased(),
                           wroteHandlersByType[type]?.contains(afterLower) == true {
                            unconfirmed = true
                        } else {
                            thirdPartyChanged = true
                        }
                    }
                }
            }

            for type in types {
                let effective = effectiveVerificationRoles[type]
                let priorAll = effective?.all ?? preRegisterBaseline[type] ?? explicitEditors?[type]
                let postAll = currentEditorProvider(type)
                if let roleHandlersProvider, let expectedRole = effective ?? preRegisterRoles[type] {
                    let postRole = roleHandlersProvider(type)
                    let roleChecks: [(String?, String?)] = [
                        (expectedRole.viewer, postRole.viewer),
                        (expectedRole.editor, postRole.editor),
                    ]
                    let hasDistinctPrior = (expectedRole.viewer != nil && expectedRole.editor != nil && !sameApp(expectedRole.viewer, expectedRole.editor))
                    if !hasDistinctPrior {
                        verifyHandler(expected: priorAll, actual: postAll, forType: type)
                    }
                    for (beforeHandler, afterHandler) in roleChecks {
                        verifyHandler(expected: beforeHandler, actual: afterHandler, forType: type)
                    }
                } else {
                    verifyHandler(expected: priorAll, actual: postAll, forType: type)
                }
            }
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

    static func registrationSummary(_ output: String, expectedExtension: URL) -> [String: String] {
        let entries = output.split(separator: "\n").filter { $0.contains(identifier + "(") }
        let expectedStd = expectedExtension.standardizedFileURL.path
        let expectedCanonical = expectedExtension.resolvingSymlinksInPath().standardizedFileURL.path
        let matching = entries.filter { line in
            guard let rawPath = extractedPluginKitPath(from: line) else { return false }
            let candidateURL = URL(fileURLWithPath: rawPath)
            let candidateStd = candidateURL.standardizedFileURL.path
            let candidateCanonical = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
            return candidateStd == expectedStd || candidateCanonical == expectedCanonical
        }
        return ["registeredCopies": String(entries.count),
                "installedCopyRegistered": String(!matching.isEmpty),
                "installedCopyEnabled": String(matching.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("+") }),
                "otherRegisteredCopies": String(entries.count - matching.count)]
    }

    static func diagnosticSummary(
        appURL: URL = Bundle.main.bundleURL,
        fileURL: URL? = nil,
        runner: Runner = run,
        orderProvider: () -> [String] = { currentOrder() },
        editorProvider: (String) -> String? = currentEditor,
        defaultsStore: UserDefaults = .standard
    ) -> String {
        let ext = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let registration = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
        var fields = registrationSummary(registration.output, expectedExtension: ext)
        if registration.status != 0 { fields["registrationQuery"] = "failed" }
        let sigStatus = QuickLookSignatureStatus.classify(
            status: runner("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path]).status
        )
        fields["signature"] = sigStatus.rawValue
        fields["extensionVersion"] = Bundle(url: ext)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        fields["firstInSavedOrder"] = String(orderProvider().first == identifier)
        fields["defaultMarkdownEditor"] = editorProvider("net.daringfireball.markdown") ?? "unknown"
        fields["diagnosticSessionSchema"] = "2"
        fields["actualFinderProvider"] = "unknown-registration-is-not-runtime-proof"
        fields["lastExplicitPreviewTest"] = defaultsStore.string(forKey: "quickLookLastProbeResult") ?? "not-run"
        fields["lastExplicitPreviewTestVersion"] = defaultsStore.string(forKey: "quickLookLastProbeVersion") ?? "unknown"
        if let date = defaultsStore.object(forKey: "quickLookLastProbeDate") as? Date {
            fields["lastExplicitPreviewTestAt"] = ISO8601DateFormatter().string(from: date)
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
            if let num = rawFlag as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
                flagState = .valid(num.boolValue)
            } else if let boolVal = rawFlag as? Bool {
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

    static func repairCurrentApp(editors: [String: String]? = nil) -> QuickLookRepairResult {
        repair(
            appURL: Bundle.main.bundleURL,
            explicitEditors: editors,
            roleHandlersProvider: { currentRoleHandlers($0) },
            setRoleHandlerProvider: { setRoleHandler($0, role: $1, $2) }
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
            stage: result.failureStage
        )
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
                    let settingsFailure = ErrorFeedback.capture(.quickLook, reason: .operationFailed, stage: settingsStage)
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
                        ErrorFeedback.present(ErrorFeedback.capture(.browser), recoveryTitle: "Copy Link", recovery: {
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
            stage: result.warningStage
        )
        return SuccessPresentation(
            title: NSLocalizedString("Quick Look registration repaired with warnings", comment: "QuickLook repair warning result"),
            message: parts.joined(separator: "\n\n"),
            warningIncident: incident
        )
    }

    private let terminationLock = NSLock()
    private var repairWaiters: [(id: UUID, timer: DispatchSourceTimer, completion: (Bool) -> Void)] = []
    private var isRepairActiveLocked = false

    /// True while a GUI Quick Look repair is mutating/restoring system registrations or preferences (H14-03).
    var hasPendingRepair: Bool {
        terminationLock.lock()
        defer { terminationLock.unlock() }
        return isRepairActiveLocked
    }

    /// Waits up to `timeout` seconds for an active GUI Quick Look repair to complete restoration
    /// and readback before allowing termination (H14-03).
    func waitForPendingRepairAsync(timeout: TimeInterval, completion: @escaping (Bool) -> Void) {
        terminationLock.lock()
        if !isRepairActiveLocked {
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
        isRepairActiveLocked = true
        terminationLock.unlock()
    }

    private func markRepairFinished() {
        terminationLock.lock()
        isRepairActiveLocked = false
        let waiters = repairWaiters
        repairWaiters.removeAll()
        terminationLock.unlock()
        for waiter in waiters {
            waiter.timer.cancel()
            DispatchQueue.main.async { waiter.completion(true) }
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
                    let presentation = Self.failurePresentation(for: result, retry: { self.show() })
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
