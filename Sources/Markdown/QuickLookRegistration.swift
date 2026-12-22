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
            return filtered.count == 1 ? .registerOnly : .invalid(message: "Unexpected arguments after --register-only")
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
            guard rest.isEmpty else { return .invalid(message: "Unexpected arguments for --default-md-state") }
            return .defaultMDState
        case "--quicklook-diagnostics":
            guard rest.isEmpty else { return .invalid(message: "Unexpected arguments for --quicklook-diagnostics") }
            return .quickLookDiagnostics
        case "--repair-quicklook":
            if rest.isEmpty { return .repairQuickLook(editorStateJSON: nil) }
            if rest.count == 2 && rest[0] == "--editor-state" {
                return .repairQuickLook(editorStateJSON: rest[1])
            }
            return .invalid(message: "Usage: FluxMarkdown --repair-quicklook [--editor-state <json>]")
        case "--quicklook-self-test":
            if rest.isEmpty { return .quickLookSelfTest(probeToken: UUID()) }
            if rest.count == 2 && rest[0] == "--probe-token" {
                guard let token = UUID(uuidString: rest[1]) else {
                    return .invalid(message: "Invalid --probe-token; use a UUID or omit the option.")
                }
                return .quickLookSelfTest(probeToken: token)
            }
            return .invalid(message: "Usage: FluxMarkdown --quicklook-self-test [--probe-token <uuid>]")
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
    enum EditorVerificationStatus: Equatable {
        case notChecked
        case preserved
        case noPriorEditor
        case unconfirmed
    }

    var errors: [String] = []
    var warnings: [String] = []
    var editorVerificationStatus: EditorVerificationStatus = .notChecked
    var succeeded: Bool { errors.isEmpty }

    var warningStage: String? {
        if warnings.contains(where: { $0.hasPrefix("cache-reset:") }) { return "qlmanage-reset" }
        if warnings.contains("editor-preservation-unconfirmed") { return "editor-preservation-unconfirmed" }
        if warnings.contains("launchservices-spotlight-scan") { return "launchservices-spotlight-scan" }
        return warnings.isEmpty ? nil : "repair-warning"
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
        if entry == "preview-order-unconfirmed" || entry == "preview-order-ledger-failed" {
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
        run(executable, arguments, timeout: 15, maxOutputBytes: defaultMaxOutputBytes)
    }

    static func run(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) -> RegistrationCommandResult {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe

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

    private static func isBenignSpotlightScanWarning(_ command: RegistrationCommandResult) -> Bool {
        // Never downgrade a timeout (-15) or launch failure (-1) to a warning (H5-14).
        guard command.status > 0 else { return false }
        let nonEmptyLines = command.output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !nonEmptyLines.isEmpty else { return false }
        let saw10822 = nonEmptyLines.contains { $0.contains("-10822") }
        guard saw10822 else { return false }
        // Reject mixed failure output where an unrelated error line accompanied -10822.
        return nonEmptyLines.allSatisfy { line in
            line.contains("-10822") || line.localizedCaseInsensitiveContains("spotlight") || line.localizedCaseInsensitiveContains("throttle")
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
                    preserveConcurrentExplicitEditors: false
                )
            }
        }
    }

    /// Full Quick Look registration repair with live pre-write preference reads, conditional
    /// editor preservation (never overwriting concurrent user changes or running on pre-registration
    /// signature failures), and readback-verified conditional rollback of both `displayOrder` and
    /// `userHasOrdered` (H6-02, H6-03, H7-02, H7-03, B7-14, B7-17, B7-19).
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
        roleHandlersProvider: ((String) -> EditorRoleHandlers)? = nil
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

        // Helper performing conditional restoration guarded by `expectedCurrent == FluxMarkdown`
        // so concurrent user editor switches A -> FluxMarkdown -> B are never reverted (H7-02, B7-17).
        func performConditionalRestore(_ targets: [String: String]) -> [String] {
            guard !targets.isEmpty else { return [] }
            if let restore {
                // Re-check current editor before calling injected restore callback too (H7-02).
                var stillHijacked: [String: String] = [:]
                for (type, prior) in targets {
                    guard prior.caseInsensitiveCompare(appIdentifier) != .orderedSame else { continue }
                    if currentEditorProvider(type)?.caseInsensitiveCompare(appIdentifier) == .orderedSame {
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

        // Step 1: Verify bundle signature BEFORE any LaunchServices/pluginkit mutation.
        // Neither auto-preserve nor concurrent-safe explicit installer snapshots should overwrite
        // a user's current non-FluxMarkdown editor when signature verification fails before registration (H6-02, B7-17).
        let sigCmd = runner("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        if sigCmd.status != 0 {
            result.errors.append("signature:\(sigCmd.status)")
            if let explicitEditors {
                if preserveConcurrentExplicitEditors {
                    result.errors += performConditionalRestore(explicitEditors)
                } else if let restore {
                    result.errors += restore(explicitEditors)
                } else {
                    result.errors += restoreEditors(explicitEditors, current: currentEditorProvider, set: setEditorProvider)
                }
            }
            return result
        }

        // Capture live editors (and optional role-specific viewer/editor handlers) right BEFORE
        // `lsregister` so unlisted Markdown UTIs and split roles are tracked accurately (H8-10, H8-12).
        let preRegisterBaseline = captureEditors()
        var preRegisterRoles: [String: EditorRoleHandlers] = [:]
        if let roleHandlersProvider {
            for type in types {
                preRegisterRoles[type] = roleHandlersProvider(type)
            }
        }

        let lsCmd = runner(
            "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister",
            ["-f", appURL.path]
        )
        if lsCmd.status != 0 {
            if isBenignSpotlightScanWarning(lsCmd) {
                result.warnings.append("launchservices-spotlight-scan")
            } else {
                result.errors.append("launchservices:\(lsCmd.status)")
            }
        }

        // In GUI auto-preserve mode, restore ONLY UTIs that `lsregister` hijacked to FluxMarkdown,
        // re-checking FluxMarkdown ownership inside the setter path so A -> FluxMarkdown -> B is preserved (H6-02, H7-02).
        if explicitEditors == nil {
            var hijackedToRestore: [String: String] = [:]
            for (type, priorEditor) in preRegisterBaseline {
                guard priorEditor.caseInsensitiveCompare(appIdentifier) != .orderedSame else { continue }
                if currentEditorProvider(type)?.caseInsensitiveCompare(appIdentifier) == .orderedSame {
                    hijackedToRestore[type] = priorEditor
                }
            }
            result.errors += performConditionalRestore(hijackedToRestore)
        }

        if result.errors.isEmpty {
            let pluginCommands: [(String, String, [String])] = [
                ("extension-add", "/usr/bin/pluginkit", ["-a", extensionURL.path]),
                ("extension-enable", "/usr/bin/pluginkit", ["-e", "use", "-i", identifier])
            ]
            for (step, executable, args) in pluginCommands {
                let command = runner(executable, args)
                if command.status != 0 {
                    result.errors.append("\(step):\(command.status)")
                    break
                }
            }
        }

        if result.errors.isEmpty {
            // Re-read LIVE Quick Look preferences right before writing so concurrent user edits
            // made during codesign/lsregister/pluginkit are preserved (H6-02, H6-03).
            let preferences = "com.apple.preferences.extensions.QuickLook"
            let before = orderSnapshotProvider()
            switch (before.displayOrder, before.userHasOrdered) {
            case (.unreadable, _), (_, .unreadable):
                result.errors.append("preview-order:unreadable")
            default:
                let priorOrder: [String]? = {
                    if case .valid(let items) = before.displayOrder { return items }
                    return nil
                }()
                let priorFlag: Bool? = {
                    if case .valid(let flag) = before.userHasOrdered { return flag }
                    return nil
                }()
                // Move only our target identifier to index 0; preserve every other existing entry verbatim.
                let targetOrder = [identifier] + (priorOrder ?? []).filter { $0 != identifier }
                let ledgerPath = ProcessInfo.processInfo.environment["FLUX_QL_CHANGE_LEDGER"]
                var ledgerOrderWritten = false
                var ledgerFlagWritten = false
                func writeChangeLedger() -> Bool {
                    guard let ledgerPath, !ledgerPath.isEmpty else { return true }
                    var payload: [String: Any] = [
                        "hasPreDisplayOrder": priorOrder != nil,
                        "hasPreUserHasOrdered": priorFlag != nil,
                        "wroteDisplayOrder": ledgerOrderWritten,
                        "wroteUserHasOrdered": ledgerFlagWritten,
                    ]
                    if let priorOrder { payload["preDisplayOrder"] = priorOrder }
                    if let priorFlag { payload["preUserHasOrdered"] = priorFlag }
                    if ledgerOrderWritten { payload["writtenDisplayOrder"] = targetOrder }
                    if ledgerFlagWritten { payload["writtenUserHasOrdered"] = true }
                    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
                        return false
                    }
                    do {
                        try data.write(to: URL(fileURLWithPath: ledgerPath), options: .atomic)
                        return true
                    } catch {
                        return false
                    }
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
                        return verified == expected ? nil : "preview-order-readback-failed"
                    default:
                        // Either our write never landed or a user concurrently modified displayOrder; do not overwrite.
                        return nil
                    }
                }

                func rollbackUserHasOrderedIfStillWritten() -> String? {
                    let live = orderSnapshotProvider().userHasOrdered
                    switch live {
                    case .unreadable:
                        return "preview-order-readback-failed"
                    case .valid(true):
                        // If the key was already `true` before we ran, nothing to roll back.
                        if priorFlag == true { return nil }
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
                        return verified == expected ? nil : "preview-order-readback-failed"
                    default:
                        return nil
                    }
                }

                ledgerOrderWritten = true
                guard writeChangeLedger() else {
                    result.errors.append("preview-order-ledger-failed")
                    break
                }
                let writeOrder = runner("/usr/bin/defaults", ["write", preferences, "displayOrder", "-array"] + targetOrder)
                if writeOrder.status != 0 {
                    result.errors.append("preview-order:\(writeOrder.status)")
                    // Even when `defaults` timed out (-15) or errored, the plist write may have already landed.
                    if let rbError = rollbackDisplayOrderIfStillWritten() {
                        result.errors.append(rbError)
                    }
                } else {
                    ledgerFlagWritten = true
                    guard writeChangeLedger() else {
                        result.errors.append("preview-order-ledger-failed")
                        if let orderRbError = rollbackDisplayOrderIfStillWritten() {
                            result.errors.append(orderRbError)
                        }
                        break
                    }
                    let writeFlag = runner("/usr/bin/defaults", ["write", preferences, "userHasOrdered", "-bool", "true"])
                    if writeFlag.status != 0 {
                        result.errors.append("preview-order:\(writeFlag.status)")
                        // Roll back BOTH keys conditionally if their live values still reflect our writes (H6-03).
                        if let flagRbError = rollbackUserHasOrderedIfStillWritten() {
                            result.errors.append(flagRbError)
                        }
                        if let orderRbError = rollbackDisplayOrderIfStillWritten() {
                            result.errors.append(orderRbError)
                        }
                    } else {
                        let verifiedAfter = orderSnapshotProvider()
                        if verifiedAfter.displayOrder == .unreadable || verifiedAfter.userHasOrdered == .unreadable {
                            result.errors.append("preview-order-readback-failed")
                            // Even when one preference key is unreadable, independently re-read and
                            // conditionally roll back the other key if it still matches our write (H8-11).
                            if let flagRbError = rollbackUserHasOrderedIfStillWritten(),
                               flagRbError != "preview-order-readback-failed" {
                                result.errors.append(flagRbError)
                            }
                            if let orderRbError = rollbackDisplayOrderIfStillWritten(),
                               orderRbError != "preview-order-readback-failed" {
                                result.errors.append(orderRbError)
                            }
                        } else if verifiedAfter.displayOrder != .valid(targetOrder) || verifiedAfter.userHasOrdered != .valid(true) {
                            // Readable preferences did not confirm our exact target values (H7-03, B7-19):
                            // roll back only keys still matching our write (preserving any concurrent edit).
                            result.errors.append("preview-order-unconfirmed")
                            if verifiedAfter.userHasOrdered == .valid(true) {
                                if let flagRbError = rollbackUserHasOrderedIfStillWritten() {
                                    result.errors.append(flagRbError)
                                }
                            }
                            if verifiedAfter.displayOrder == .valid(targetOrder) {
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

        // Explicit caller snapshot (e.g. installer `--editor-state`): when `preserveConcurrentExplicitEditors`
        // is enabled, start from the FULL live pre-registration baseline so an empty (`{}`) or partial
        // explicit snapshot still protects unlisted Markdown UTIs from hijack, then overlay supplied entries
        // while preferring any newer non-FluxMarkdown editor captured pre-registration (B7-17, H7-02, H8-10).
        if let explicitEditors {
            if preserveConcurrentExplicitEditors {
                var effectiveTargets: [String: String] = [:]
                for (type, preReg) in preRegisterBaseline
                    where preReg.caseInsensitiveCompare(appIdentifier) != .orderedSame {
                    effectiveTargets[type] = preReg
                }
                for (type, savedEditor) in explicitEditors {
                    if let preReg = preRegisterBaseline[type],
                       preReg.caseInsensitiveCompare(appIdentifier) != .orderedSame,
                       preReg.caseInsensitiveCompare(savedEditor) != .orderedSame {
                        effectiveTargets[type] = preReg
                    } else {
                        effectiveTargets[type] = savedEditor
                    }
                }
                result.errors += performConditionalRestore(effectiveTargets)
            } else if let restore {
                result.errors += restore(explicitEditors)
            } else {
                result.errors += restoreEditors(explicitEditors, current: currentEditorProvider, set: setEditorProvider)
            }
        }

        // Verify post-registration editor preservation honestly, including missing/nil lookups and
        // viewer/editor role divergence, without overwriting a concurrently selected third-party app (H8-12).
        if result.succeeded {
            var checkedPriorNonSelf = 0
            var unconfirmed = false
            for type in types {
                let priorAll = preRegisterBaseline[type] ?? explicitEditors?[type]
                let postAll = currentEditorProvider(type)
                if let priorAll, priorAll.caseInsensitiveCompare(appIdentifier) != .orderedSame {
                    checkedPriorNonSelf += 1
                    if postAll == nil || postAll?.caseInsensitiveCompare(appIdentifier) == .orderedSame {
                        unconfirmed = true
                    }
                }
                if let roleHandlersProvider, let preRole = preRegisterRoles[type] {
                    let postRole = roleHandlersProvider(type)
                    for (beforeHandler, afterHandler) in [(preRole.viewer, postRole.viewer), (preRole.editor, postRole.editor)] {
                        if let beforeHandler, beforeHandler.caseInsensitiveCompare(appIdentifier) != .orderedSame {
                            checkedPriorNonSelf += 1
                            if afterHandler == nil || afterHandler?.caseInsensitiveCompare(appIdentifier) == .orderedSame {
                                unconfirmed = true
                            }
                        }
                    }
                }
            }
            if unconfirmed {
                result.editorVerificationStatus = .unconfirmed
                if !result.warnings.contains("editor-preservation-unconfirmed") {
                    result.warnings.append("editor-preservation-unconfirmed")
                }
            } else if checkedPriorNonSelf > 0 {
                result.editorVerificationStatus = .preserved
            } else {
                result.editorVerificationStatus = .noPriorEditor
            }
        }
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

    static func diagnosticSummary(appURL: URL = Bundle.main.bundleURL, fileURL: URL? = nil,
                                  runner: Runner = run) -> String {
        let ext = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        let registration = runner("/usr/bin/pluginkit", ["-m", "-A", "-D", "-v", "-i", identifier])
        var fields = registrationSummary(registration.output, expectedExtension: ext)
        if registration.status != 0 { fields["registrationQuery"] = "failed" }
        let sigStatus = QuickLookSignatureStatus.classify(
            status: runner("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path]).status
        )
        fields["signature"] = sigStatus.rawValue
        fields["extensionVersion"] = Bundle(url: ext)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        fields["firstInSavedOrder"] = String(currentOrder().first == identifier)
        fields["defaultMarkdownEditor"] = currentEditor("net.daringfireball.markdown") ?? "unknown"
        fields["diagnosticSessionSchema"] = "2"
        fields["actualFinderProvider"] = "unknown-registration-is-not-runtime-proof"
        fields["lastExplicitPreviewTest"] = UserDefaults.standard.string(forKey: "quickLookLastProbeResult") ?? "not-run"
        fields["lastExplicitPreviewTestVersion"] = UserDefaults.standard.string(forKey: "quickLookLastProbeVersion") ?? "unknown"
        if let date = UserDefaults.standard.object(forKey: "quickLookLastProbeDate") as? Date {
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
            roleHandlersProvider: { currentRoleHandlers($0) }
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

    static func failurePresentation(
        for result: QuickLookRepairResult,
        retry: @escaping () -> Void,
        openDownload: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) -> FailurePresentation {
        let incident = ErrorFeedback.capture(
            .quickLook,
            error: result.primaryErrorCode,
            reason: result.failureReason,
            stage: result.failureStage
        )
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
            let messageKey = result.editorVerificationStatus == .preserved
                ? "Try selecting the file in Finder and pressing Space. Your default editor was preserved."
                : "Try selecting the file in Finder and pressing Space."
            return SuccessPresentation(
                title: NSLocalizedString("Quick Look registration repaired", comment: "QuickLook repair result"),
                message: NSLocalizedString(messageKey, comment: "QuickLook repair advice"),
                warningIncident: nil
            )
        }
        var parts: [String] = []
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

    func show() {
        guard !running else { return }
        running = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = QuickLookRegistration.repairCurrentApp()
            DispatchQueue.main.async {
                self.running = false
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
