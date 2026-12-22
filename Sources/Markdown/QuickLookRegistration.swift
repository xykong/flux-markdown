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
                i += (i + 1 < rawArgs.count) ? 2 : 1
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
    var errors: [String] = []
    var warnings: [String] = []
    var succeeded: Bool { errors.isEmpty }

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

    var failureStage: String? {
        guard let first = errors.first else { return nil }
        let parsed = Self.parsedError(first)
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
        guard let first = errors.first else { return nil }
        if first == "invalid-app-or-editor-state" {
            return CocoaError(.fileReadNoSuchFile)
        }
        let parsed = Self.parsedError(first)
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

    static func currentEditor(_ type: String) -> String? {
        LSCopyDefaultRoleHandlerForContentType(type as CFString, .all)?.takeRetainedValue() as String?
    }

    static func setEditor(_ type: String, _ editor: String) -> OSStatus {
        LSSetDefaultRoleHandlerForContentType(type as CFString, .all, editor as CFString)
    }

    static func restoreEditors(_ state: [String: String],
                               current: (String) -> String? = currentEditor,
                               set: (String, String) -> OSStatus = setEditor) -> [String] {
        state.keys.sorted().compactMap { type in
            let expected = state[type]!
            if current(type)?.caseInsensitiveCompare(expected) == .orderedSame { return nil }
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
    /// Editor restoration is attempted even when registration fails.
    static func repair(appURL: URL, editors: [String: String], order: [String],
                       runner: Runner = run,
                       restore: ([String: String]) -> [String] = { restoreEditors($0) }) -> QuickLookRepairResult {
        repair(appURL: appURL, editors: editors, orderState: order.isEmpty ? .absent : .valid(order), runner: runner, restore: restore)
    }

    static func repair(appURL: URL, editors: [String: String], orderState: SavedOrderState,
                       runner: Runner = run,
                       restore: ([String: String]) -> [String] = { restoreEditors($0) }) -> QuickLookRepairResult {
        var result = QuickLookRepairResult()
        let extensionURL = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex")
        guard appURL.isFileURL, appURL.pathExtension == "app", validEditorState(editors),
              FileManager.default.fileExists(atPath: extensionURL.path) else {
            result.errors.append("invalid-app-or-editor-state"); return result
        }
        let commands: [(String, String, [String])] = [
            ("signature", "/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path]),
            ("launchservices", "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", ["-f", appURL.path]),
            ("extension-add", "/usr/bin/pluginkit", ["-a", extensionURL.path]),
            ("extension-enable", "/usr/bin/pluginkit", ["-e", "use", "-i", identifier])
        ]
        for (step, executable, args) in commands {
            let command = runner(executable, args)
            if command.status != 0 {
                if step == "launchservices", isBenignSpotlightScanWarning(command) {
                    result.warnings.append("launchservices-spotlight-scan")
                } else {
                    result.errors.append("\(step):\(command.status)"); break
                }
            }
        }
        if result.errors.isEmpty {
            // Prioritize this preview provider without changing the default editor or dropping existing entries (H5-15).
            let preferences = "com.apple.preferences.extensions.QuickLook"
            switch orderState {
            case .unreadable:
                result.errors.append("preview-order:unreadable")
            case .absent, .valid:
                let previousEntries: [String]? = {
                    if case .valid(let items) = orderState { return items }
                    return nil
                }()
                // Move only our target identifier to index 0; preserve every other existing entry verbatim.
                let preservedOthers = (previousEntries ?? []).filter { $0 != identifier }
                let writeOrder = runner("/usr/bin/defaults", ["write", preferences, "displayOrder", "-array", identifier] + preservedOthers)
                if writeOrder.status != 0 {
                    result.errors.append("preview-order:\(writeOrder.status)")
                } else {
                    let writeFlag = runner("/usr/bin/defaults", ["write", preferences, "userHasOrdered", "-bool", "true"])
                    if writeFlag.status != 0 {
                        // Roll back displayOrder when userHasOrdered write fails so both keys remain consistent (H5-15).
                        if let prior = previousEntries {
                            _ = runner("/usr/bin/defaults", ["write", preferences, "displayOrder", "-array"] + prior)
                        } else {
                            _ = runner("/usr/bin/defaults", ["delete", preferences, "displayOrder"])
                        }
                        result.errors.append("preview-order:\(writeFlag.status)")
                    } else {
                        let reset = runner("/usr/bin/qlmanage", ["-r"])
                        if reset.status != 0 { result.warnings.append("cache-reset:\(reset.status)") }
                    }
                }
            }
        }
        result.errors += restore(editors)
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

    static func currentOrderState() -> SavedOrderState {
        guard let domain = UserDefaults.standard.persistentDomain(forName: "com.apple.preferences.extensions.QuickLook"),
              let raw = domain["displayOrder"] else {
            return .absent
        }
        guard let list = raw as? [String] else {
            return .unreadable
        }
        return .valid(list)
    }

    static func currentOrder() -> [String] {
        if case .valid(let items) = currentOrderState() { return items }
        return []
    }

    static func repairCurrentApp(editors: [String: String]? = nil) -> QuickLookRepairResult {
        repair(appURL: Bundle.main.bundleURL, editors: editors ?? editorState(), orderState: currentOrderState())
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
                let alert = NSAlert()
                alert.messageText = NSLocalizedString("Quick Look registration repaired", comment: "QuickLook repair result")
                alert.informativeText = NSLocalizedString("Try selecting the file in Finder and pressing Space. Your default editor was preserved.", comment: "QuickLook repair advice")
                alert.addButton(withTitle: NSLocalizedString("Test Quick Look", comment: "QuickLook self-test"))
                alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Cancel"))
                if alert.runModal() == .alertFirstButtonReturn {
                    NotificationCenter.default.post(name: Notification.Name("FluxMarkdown.TestQuickLook"), object: nil)
                }
            }
        }
    }
}
