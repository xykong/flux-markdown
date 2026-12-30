import AppKit
import Darwin
import WebKit
import os.log

enum CLIPathValidationError: Error, Equatable {
    case emptyPath
    case outputEqualsInput
    case outputIsDirectory
    case invalidOutputParent(Int32)
}

enum CLIExportStage: String {
    case validateArguments = "validate-arguments"
    case resolveInput = "resolve-input"
    case readInput = "read-input"
    case loadRenderer = "load-renderer"
    case renderDocument = "render-document"
    case prepareExport = "prepare-export"
    case printPDF = "print-pdf"
    case timeout = "timeout"

    var incidentStage: String {
        switch self {
        case .validateArguments: return "validate-input"
        case .resolveInput, .readInput: return "read-input"
        case .loadRenderer: return "load-renderer"
        case .renderDocument: return "render-markdown"
        case .prepareExport: return "prepare-export"
        case .printPDF: return "print-pdf"
        case .timeout: return "timeout"
        }
    }
}

final class CLIAppDelegate: NSObject, NSApplicationDelegate {
    private var exporter: CLIExporter?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        guard case .exportPDF(let inputPath, let outputPath) = CLIArgumentRouter.parse(args) else {
            fputs("Usage: FluxMarkdown --export-pdf <input.md> [output.pdf]\n", stderr)
            CLIErrorGuidance.printReport(kind: .exportPDF, stage: .validateArguments)
            exit(1)
        }

        exporter = CLIExporter.prepareCommandExporter(
            rawInputPath: inputPath,
            rawOutputPath: outputPath
        )
        exporter?.run()
    }
}

final class CLIExporter: NSObject {
    static let defaultTimeoutSeconds: TimeInterval = 60

    static func parseArguments(_ args: [String]) -> (rawInputURL: URL, outputURL: URL)? {
        guard case .exportPDF(let inputPath, let outputPath) = CLIArgumentRouter.parse(args) else {
            return nil
        }
        let cwd = FileManager.default.currentDirectoryPath
        let rawInputAbs = DocumentOpenSupport.rawAbsolutePath(inputPath, relativeTo: cwd)
        let rawInputURL = URL(fileURLWithPath: rawInputAbs, isDirectory: false)
        let resolvedInput = (try? DocumentOpenSupport.resolveRawPathForOpening(inputPath, relativeTo: cwd).get()) ?? rawInputURL
        let resolvedOutput: URL
        if let explicit = try? resolveOutputDestination(
            rawOutputPath: outputPath,
            resolvedInputURL: resolvedInput,
            currentDirectory: cwd
        ).get() {
            resolvedOutput = explicit
        } else {
            resolvedOutput = outputPath.map {
                URL(fileURLWithPath: DocumentOpenSupport.rawAbsolutePath($0, relativeTo: cwd), isDirectory: false)
            } ?? resolvedInput.deletingPathExtension().appendingPathExtension("pdf")
        }
        return (rawInputURL, resolvedOutput)
    }

    /// Resolves an explicit or default CLI PDF output path using POSIX kernel `realpath` on the
    /// raw parent directory BEFORE Foundation URL normalization collapses `symlink/..` segments (H6-01).
    static func resolveOutputDestination(
        rawOutputPath: String?,
        resolvedInputURL: URL,
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> Result<URL, CLIPathValidationError> {
        guard let rawOutput = rawOutputPath else {
            let defaultURL = resolvedInputURL.deletingPathExtension().appendingPathExtension("pdf")
            return .success(defaultURL)
        }
        guard !rawOutput.isEmpty else {
            return .failure(.emptyPath)
        }
        let rawAbs = DocumentOpenSupport.rawAbsolutePath(rawOutput, relativeTo: currentDirectory)
        if rawAbs == "/" || rawAbs.hasSuffix("/") {
            return .failure(.outputIsDirectory)
        }
        guard let lastSlash = rawAbs.lastIndex(of: "/") else {
            return .failure(.emptyPath)
        }
        let rawParent = lastSlash == rawAbs.startIndex ? "/" : String(rawAbs[..<lastSlash])
        let leaf = String(rawAbs[rawAbs.index(after: lastSlash)...])
        if leaf.isEmpty || leaf == "." || leaf == ".." {
            return .failure(.outputIsDirectory)
        }
        var err: Int32 = 0
        let resolvedParentPtr: UnsafeMutablePointer<CChar>? = rawParent.withCString { cstr in
            let ptr = Darwin.realpath(cstr, nil)
            if ptr == nil { err = errno }
            return ptr
        }
        guard let parentPtr = resolvedParentPtr else {
            return .failure(.invalidOutputParent(err))
        }
        defer { free(parentPtr) }
        let resolvedParentPath = String(cString: parentPtr)
        var parentStat = stat()
        guard resolvedParentPath.withCString({ stat($0, &parentStat) }) == 0 else {
            return .failure(.invalidOutputParent(errno))
        }
        guard (parentStat.st_mode & S_IFMT) == S_IFDIR else {
            return .failure(.invalidOutputParent(ENOTDIR))
        }
        let outputURL = URL(fileURLWithPath: resolvedParentPath, isDirectory: true)
            .appendingPathComponent(leaf, isDirectory: false)
        var outStat = stat()
        if outputURL.withUnsafeFileSystemRepresentation({ p -> Int32 in
            guard let p else { return -1 }
            return stat(p, &outStat)
        }) == 0 && (outStat.st_mode & S_IFMT) == S_IFDIR {
            return .failure(.outputIsDirectory)
        }
        return .success(outputURL)
    }

    /// Rejects directory destinations and any destination that aliases the raw or resolved input file.
    static func validateOutputDestination(
        rawInputURL: URL,
        resolvedInputURL: URL?,
        outputURL: URL
    ) -> CLIPathValidationError? {
        guard !outputURL.path.isEmpty else { return .emptyPath }
        var isDir: ObjCBool = false
        let outStd = outputURL.standardizedFileURL.path
        let outResolved = outputURL.resolvingSymlinksInPath().standardizedFileURL.path
        if FileManager.default.fileExists(atPath: outStd, isDirectory: &isDir), isDir.boolValue {
            return .outputIsDirectory
        }
        if FileManager.default.fileExists(atPath: outResolved, isDirectory: &isDir), isDir.boolValue {
            return .outputIsDirectory
        }

        var protectedURLs = [rawInputURL]
        if let resolvedInputURL {
            protectedURLs.append(resolvedInputURL)
        }
        let inputIdentity = (resolvedInputURL ?? rawInputURL).withUnsafeFileSystemRepresentation { p -> FileIdentity? in
            guard let p else { return nil }
            var st = stat()
            guard stat(p, &st) == 0 else { return nil }
            return FileIdentity(st)
        }
        if WebRendererHost.isProtectedOutputCollision(
            destinationURL: outputURL,
            protectedInputURLs: protectedURLs,
            protectedInputIdentity: inputIdentity
        ) {
            return .outputEqualsInput
        }
        return nil
    }

    private let rawInputPath: String
    private let rawOutputPath: String?
    private let currentDirectoryProvider: () -> String
    private var resolvedCurrentDirectory: String?
    private var rawInputURL: URL
    private var outputURL: URL
    private let timeoutSeconds: TimeInterval
    private let exitHandler: (Int32) -> Void
    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "CLIExporter")

    private var resolvedInputURL: URL?
    private var inputIdentity: FileIdentity?
    private var outputDestinationExpectation: DestinationExpectation?
    private var webView: WKWebView?
    private var offscreenWindow: NSWindow?
    private var rendererReady = false
    private var rendererBundleSchemeHandler: RendererBundleSchemeHandler?
    private var localSchemeHandler: LocalSchemeHandler?
    private var loadedContent = ""
    private var loadedTruncated = false
    private var imageAnalysis: MarkdownImageDataCollector.AnalysisResult?

    private let stateLock = NSLock()
    private var finished = false
    private var deadlineTimer: DispatchSourceTimer?
    private var exportDeadlineMonotonic: TimeInterval?
    private var activeFormattingSignalAbort: ((Int32) -> Void)?
    private var activePrintArbiter: PDFPublicationArbiter?
    private var cancelActivePrint: ((@escaping () -> Void) -> Void)?
    private var loadedRenderingPreferences: WebRendererHost.RenderingPreferences?
    /// Injectable read-only rendering preferences snapshot provider (defaults to non-migrating `readOnly()`, H8-08/H8-09).
    var renderingPreferencesProvider: () -> WebRendererHost.RenderingPreferences = {
        WebRendererHost.RenderingPreferences.readOnly()
    }
    /// Test hook invoked inside async `run()` before input/output path resolution so timeout can be tested deterministically.
    var beforePathResolutionHook: (() -> Void)?
    /// Optional host bundle override for XCTest where `Bundle.main` is the test runner rather than `FluxMarkdown.app` (H26-09).
    internal var rendererBundleForTesting: Bundle?

    convenience init(input: URL, output: URL) {
        self.init(rawInputURL: input, outputURL: output)
    }

    convenience init(
        rawInputURL: URL,
        outputURL: URL,
        timeoutSeconds: TimeInterval = CLIExporter.defaultTimeoutSeconds,
        exitHandler: @escaping (Int32) -> Void = { exit($0) }
    ) {
        self.init(
            rawInputPath: rawInputURL.path,
            rawOutputPath: outputURL.path,
            currentDirectoryProvider: { FileManager.default.currentDirectoryPath },
            timeoutSeconds: timeoutSeconds,
            exitHandler: exitHandler
        )
    }

    convenience init(
        rawInputPath: String,
        rawOutputPath: String?,
        currentDirectory: String,
        timeoutSeconds: TimeInterval = CLIExporter.defaultTimeoutSeconds,
        exitHandler: @escaping (Int32) -> Void = { exit($0) }
    ) {
        self.init(
            rawInputPath: rawInputPath,
            rawOutputPath: rawOutputPath,
            currentDirectoryProvider: { currentDirectory },
            timeoutSeconds: timeoutSeconds,
            exitHandler: exitHandler
        )
    }

    /// Entry-point factory shared by `main.swift` and unit tests: arms the 60s wall-clock deadline
    /// and termination signal handlers with raw arguments alone BEFORE any working-directory lookup
    /// or preference I/O (H-11).
    static func prepareCommandExporter(
        rawInputPath: String,
        rawOutputPath: String?,
        currentDirectoryProvider: @escaping () -> String = { FileManager.default.currentDirectoryPath },
        timeoutSeconds: TimeInterval = CLIExporter.defaultTimeoutSeconds,
        exitHandler: @escaping (Int32) -> Void = { exit($0) },
        installSignals: Bool = true
    ) -> CLIExporter {
        let exporter = CLIExporter(
            rawInputPath: rawInputPath,
            rawOutputPath: rawOutputPath,
            currentDirectoryProvider: currentDirectoryProvider,
            timeoutSeconds: timeoutSeconds,
            exitHandler: exitHandler
        )
        exporter.armWallClockDeadline()
        if installSignals {
            exporter.installTerminationSignalHandlers()
        }
        return exporter
    }

    init(
        rawInputPath: String,
        rawOutputPath: String?,
        currentDirectoryProvider: @escaping () -> String = { FileManager.default.currentDirectoryPath },
        timeoutSeconds: TimeInterval = CLIExporter.defaultTimeoutSeconds,
        exitHandler: @escaping (Int32) -> Void = { exit($0) }
    ) {
        self.rawInputPath = rawInputPath
        self.rawOutputPath = rawOutputPath
        self.currentDirectoryProvider = currentDirectoryProvider
        // H-11: Never invoke `FileManager.default.currentDirectoryPath` synchronously in `init`.
        // Use explicit absolute paths immediately; relative paths resolve on the bounded worker
        // AFTER `armWallClockDeadline()` has armed the 60s timer.
        if rawInputPath.hasPrefix("/") {
            self.rawInputURL = URL(fileURLWithPath: rawInputPath, isDirectory: false)
        } else {
            self.rawInputURL = URL(fileURLWithPath: "/" + rawInputPath, isDirectory: false)
        }
        if let rawOutputPath, rawOutputPath.hasPrefix("/") {
            self.outputURL = URL(fileURLWithPath: rawOutputPath, isDirectory: false)
        } else {
            self.outputURL = self.rawInputURL.deletingPathExtension().appendingPathExtension("pdf")
        }
        self.timeoutSeconds = timeoutSeconds
        self.exitHandler = exitHandler
    }

    private func isFinished() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return finished
    }

    /// Test hook overriding the bounded pre-commit cleanup wait on timeout (H9-18).
    var timeoutCleanupGraceSecondsForTesting: TimeInterval?
    /// Test hook overriding the bounded grace watchdog when a timeout/signal hits `.commitInProgress` (H13-08).
    var commitWatchdogGraceSecondsForTesting: TimeInterval?
    /// Test hook capturing the formatted stderr report for deterministic localization assertions (H13-25).
    var reportOutputHandlerForTesting: ((String) -> Void)?
    /// Test hook capturing the human-facing localized error headline emitted to stderr/stdout (H15-21).
    var messageOutputHandlerForTesting: ((String) -> Void)?
    private var commitWatchdogTimer: DispatchSourceTimer?
    private var precomputedTimeoutStrings: CLIErrorGuidance.PrecomputedStrings?

    internal func installActivePrintForTesting(arbiter: PDFPublicationArbiter, cancelPrint: @escaping () -> Void) {
        stateLock.lock()
        activePrintArbiter = arbiter
        cancelActivePrint = { done in
            cancelPrint()
            done()
        }
        stateLock.unlock()
    }

    internal func precomputeLocalizationForTesting(languagePreference: String) {
        let strings = CLIErrorGuidance.precomputeTimeoutStrings(languagePreference: languagePreference)
        stateLock.lock()
        precomputedTimeoutStrings = strings
        loadedRenderingPreferences = WebRendererHost.RenderingPreferences(
            fromSnapshot: ["uiLanguage": languagePreference],
            fontSizeOverride: 14
        )
        stateLock.unlock()
    }

    internal func triggerNormalPreservedConflictCompletionForTesting(_ conflict: PDFPublicationArbiter.PreservedConflict) {
        finishOnce(
            exitCode: 1,
            reportKind: .exportPDF,
            stage: .printPDF,
            fromPrintCompletion: true,
            preservedConflict: conflict
        )
    }

    internal func installActivePrintWithAsyncCleanupForTesting(
        arbiter: PDFPublicationArbiter,
        cancelPrint: @escaping (@escaping () -> Void) -> Void
    ) {
        stateLock.lock()
        activePrintArbiter = arbiter
        cancelActivePrint = cancelPrint
        stateLock.unlock()
    }

    /// R43 Host F-01 & R44 Host F-16: Formats a localized local-only stderr recovery message when a
    /// competing save changed the destination during atomic PDF publication and its displaced bytes
    /// were preserved on disk. Uses precomputed or fast-in-memory localized formats so deadline
    /// paths stay strictly in memory, while local paths stay exclusively on stderr.
    private static func preservedConflictStderrMessage(
        destinationPath: String,
        preservedConflict: PDFPublicationArbiter.PreservedConflict,
        languagePreference: String?,
        precomputedStrings: CLIErrorGuidance.PrecomputedStrings?
    ) -> String {
        let format: String
        if preservedConflict.isHidden {
            format = precomputedStrings?.preservedConflictHiddenFormat
                ?? CLIErrorGuidance.localized(
                    CLIErrorGuidance.preservedConflictHiddenFormatKey,
                    languagePreference: languagePreference,
                    fastInMemory: true
                )
        } else {
            format = precomputedStrings?.preservedConflictVisibleFormat
                ?? CLIErrorGuidance.localized(
                    CLIErrorGuidance.preservedConflictVisibleFormatKey,
                    languagePreference: languagePreference,
                    fastInMemory: true
                )
        }
        return String(format: format, destinationPath, preservedConflict.url.path) + "\n"
    }

    private func finishOnce(
        exitCode: Int32,
        message: String? = nil,
        localizedCauseKey: String? = nil,
        localizedCauseArgs: [String] = [],
        toStdout: Bool = false,
        reportKind: FailureKind? = nil,
        stage: CLIExportStage? = nil,
        error: Error? = nil,
        reason: IncidentReason? = nil,
        renderingBlocker: FailureKind? = nil,
        imageFailureCategory: ImageBlockerCategory? = nil,
        fromTimeout: Bool = false,
        fromPrintCompletion: Bool = false,
        preservedConflict: PDFPublicationArbiter.PreservedConflict? = nil
    ) {
        stateLock.lock()
        guard !finished else {
            stateLock.unlock()
            return
        }
        var effectiveExitCode = exitCode
        var effectiveMessage = message
        var effectiveCauseKey = localizedCauseKey
        var effectiveCauseArgs = localizedCauseArgs
        var effectiveToStdout = toStdout
        var effectiveReportKind = reportKind
        var effectiveStage = stage
        var effectiveError = error
        var effectiveReason = reason
        var effectiveRenderingBlocker = renderingBlocker
        var effectiveImageFailureCategory = imageFailureCategory
        var effectivePreservedConflict = preservedConflict
        var shouldRunCancelCleanup = (exitCode != 0)
        var formatCompletedSuccessOutPath: String? = nil
        var formatPreservedConflictOutPath: String? = nil
        // Arbitrate EVERY competing failure (timeout, signals, AND late WebKit/navigation errors) through
        // the shared PDFPublicationArbiter so a live `.committing` file rename is never interrupted,
        // while an ALREADY `.completed(TerminalResult)` outcome settles cleanly off-main including
        // any preserved displaced-file recovery path (H14, H9-19, H12-06, R43 Host F-01).
        if !fromPrintCompletion, let arbiter = activePrintArbiter {
            switch arbiter.resolveExternalInterruptWithResult() {
            case .cancelledBeforeCommit:
                break
            case .commitInProgress:
                // Never drop the deadline or signal forever if the final publication operation itself
                // stalls: arm ONE bounded commit watchdog reporting an indeterminate outcome on expiry (H13-08).
                if commitWatchdogTimer == nil {
                    let commitGrace = commitWatchdogGraceSecondsForTesting ?? min(5.0, max(0.5, timeoutSeconds / 2.0))
                    let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                    watchdog.schedule(deadline: .now() + max(0.05, commitGrace))
                    watchdog.setEventHandler { [weak self] in
                        self?.forceFinishStalledCommit(exitCode: exitCode == 0 ? 1 : exitCode)
                    }
                    commitWatchdogTimer = watchdog
                    stateLock.unlock()
                    watchdog.resume()
                    return
                }
                stateLock.unlock()
                return
            case .alreadyCancelled:
                stateLock.unlock()
                return
            case .alreadyCompleted(let terminalResult):
                shouldRunCancelCleanup = false
                let outPath = outputURL.path
                if terminalResult.succeeded {
                    // H33-13: Never perform bundle localization while holding `stateLock` or on a
                    // deadline/signal path; copy the outcome under lock and format from precomputed
                    // memory strings after releasing `stateLock`.
                    formatCompletedSuccessOutPath = outPath
                    effectiveExitCode = 0
                    effectiveMessage = nil
                    effectiveCauseKey = nil
                    effectiveCauseArgs = []
                    effectiveToStdout = true
                    effectiveReportKind = nil
                    effectiveStage = nil
                    effectiveError = nil
                    effectiveReason = nil
                    effectiveRenderingBlocker = nil
                    effectiveImageFailureCategory = nil
                    effectivePreservedConflict = nil
                } else if let conflict = terminalResult.preservedConflict {
                    effectiveExitCode = 1
                    effectivePreservedConflict = conflict
                    formatPreservedConflictOutPath = outPath
                    effectiveMessage = nil
                    effectiveCauseKey = nil
                    effectiveCauseArgs = []
                    effectiveToStdout = false
                    effectiveReportKind = .exportPDF
                    effectiveStage = .printPDF
                    effectiveError = DestinationPublicationError.destinationChangedPreservingFile(
                        conflict.url,
                        isHiddenStaging: conflict.isHidden
                    )
                    effectiveReason = .operationFailed
                    effectiveRenderingBlocker = nil
                } else {
                    effectiveExitCode = 1
                    effectiveMessage = nil
                    effectiveCauseKey = "PDF file could not be created at %@."
                    effectiveCauseArgs = [outPath]
                    effectiveToStdout = false
                    effectiveReportKind = .exportPDF
                    effectiveStage = .printPDF
                    effectiveError = nil
                    effectiveReason = nil
                    effectiveRenderingBlocker = nil
                    effectiveImageFailureCategory = nil
                    effectivePreservedConflict = nil
                }
            }
        } else if let conflict = effectivePreservedConflict, effectiveExitCode != 0 {
            formatPreservedConflictOutPath = outputURL.path
            effectiveMessage = nil
            effectiveCauseKey = nil
            effectiveCauseArgs = []
            if effectiveError == nil {
                effectiveError = DestinationPublicationError.destinationChangedPreservingFile(
                    conflict.url,
                    isHiddenStaging: conflict.isHidden
                )
            }
            if effectiveReason == nil {
                effectiveReason = .operationFailed
            }
        }
        finished = true
        let timer = deadlineTimer
        deadlineTimer = nil
        let commitTimer = commitWatchdogTimer
        commitWatchdogTimer = nil
        let cancelPrint = cancelActivePrint
        cancelActivePrint = nil
        activePrintArbiter = nil
        let cachedLanguage = loadedRenderingPreferences?.uiLanguage ?? "unknown"
        let cachedTimeoutStrings = precomputedTimeoutStrings
        let capturedDeadlineMonotonic = exportDeadlineMonotonic
        let graceSeconds = timeoutCleanupGraceSecondsForTesting ?? min(0.5, max(0.05, timeoutSeconds / 4.0))
        let outputGrace = terminalOutputGraceSecondsForTesting ?? min(2.0, max(0.25, timeoutSeconds / 4.0))
        stateLock.unlock()

        if let outPath = formatCompletedSuccessOutPath {
            let fmt = cachedTimeoutStrings?.pdfExportedSuccessFormat ?? CLIErrorGuidance.pdfExportedSuccessFallbackFormat
            effectiveMessage = String(format: fmt, outPath) + "\n"
        } else if let conflict = effectivePreservedConflict, let outPath = formatPreservedConflictOutPath {
            effectiveMessage = Self.preservedConflictStderrMessage(
                destinationPath: outPath,
                preservedConflict: conflict,
                languagePreference: cachedLanguage,
                precomputedStrings: cachedTimeoutStrings
            )
        }

        timer?.cancel()
        commitTimer?.cancel()

        // Capture completeness warning upfront so both rich and fast-fallback paths share it.
        let (completenessWarning, completenessStatus): (String?, CLIErrorGuidance.TSVCompletenessStatus?) = {
            stateLock.lock()
            let w = pendingCompletenessWarning
            let s = pendingCompletenessStatus
            pendingCompletenessWarning = nil
            pendingCompletenessStatus = nil
            stateLock.unlock()
            return (w, s)
        }()

        func composeAndEmit(
            exitCode finalExitCode: Int32,
            formattedMessage: String?,
            formattedReport: String?,
            writeBudget: TimeInterval
        ) {
            stateLock.lock()
            activeFormattingSignalAbort = nil
            let signalsToCancel = signalSources
            signalSources = []
            stateLock.unlock()
            for src in signalsToCancel { src.cancel() }

            let finalReportText: String?
            if let completenessWarning {
                if let formattedReport {
                    finalReportText = completenessWarning + formattedReport
                } else {
                    finalReportText = completenessWarning
                }
            } else {
                finalReportText = formattedReport
            }
            // H23-13, H24-36, H25-24: Place a concise completeness marker at the VERY BEGINNING of the
            // first stdout record selected directly from `TSVCompletenessStatus` (independent of UI
            // locale) when a limited/unknown TSV PDF succeeds, AND require BOTH stdout and stderr delivery.
            let finalMessage: String?
            let requireCompletenessDelivery: Bool
            if finalExitCode == 0, effectiveToStdout, let completenessWarning {
                let marker: String
                switch completenessStatus {
                case .unknown:
                    marker = "[COMPLETENESS UNKNOWN] "
                case .limited, .complete, .none:
                    marker = "[LIMITED PREVIEW] "
                }
                if let formattedMessage {
                    let prefix = formattedMessage.hasSuffix("\n") ? formattedMessage : (formattedMessage + "\n")
                    finalMessage = marker + prefix + completenessWarning
                } else {
                    finalMessage = marker + completenessWarning
                }
                requireCompletenessDelivery = true
            } else {
                finalMessage = formattedMessage
                requireCompletenessDelivery = false
            }
            emitTerminalOutputAndExit(
                exitCode: finalExitCode,
                message: finalMessage,
                messageToStdout: effectiveToStdout,
                report: finalReportText,
                requireCompletenessDelivery: requireCompletenessDelivery,
                budgetSeconds: writeBudget
            )
        }

        if shouldRunCancelCleanup, let cancelPrint {
            // Bound pre-commit cleanup on EVERY failure path (timeout, signal, WebContent crash,
            // navigation error) and wait for the ACTUAL staging-PDF removal completion within the
            // grace budget rather than merely returning when cleanup was queued (H9-18, H11-15, H18-15).
            let done = DispatchSemaphore(value: 0)
            let signalOnceLock = NSLock()
            var signaled = false
            let signalCompletion: () -> Void = {
                signalOnceLock.lock()
                let shouldSignal = !signaled
                signaled = true
                signalOnceLock.unlock()
                if shouldSignal { done.signal() }
            }
            DispatchQueue.global(qos: .utility).async {
                cancelPrint(signalCompletion)
            }
            _ = done.wait(timeout: .now() + graceSeconds)
        }

        // H34-04: Prebuild a minimal in-memory fallback message & report BEFORE any potentially
        // blocking localization or `DiagnosticEnvironment.current` persistent-domain read. Keep a
        // dedicated final-exit watchdog and live SIGINT/SIGTERM abort armed across formatting so a
        // stalled preferences service can never cause the CLI to outlive its configured deadline.
        let needsRichFormatting = !fromTimeout
            && ((effectiveMessage == nil && effectiveCauseKey != nil)
                || (effectiveExitCode != 0 && effectiveReportKind != nil && effectiveStage != nil))

        if !needsRichFormatting {
            var fastMsg = effectiveMessage
            if fastMsg == nil, let causeKey = effectiveCauseKey {
                if fromTimeout && causeKey == CLIErrorGuidance.pdfExportTimedOutCauseKey,
                   let precomputedHeadline = cachedTimeoutStrings?.pdfTimeoutHeadline {
                    fastMsg = precomputedHeadline + "\n"
                } else {
                    fastMsg = CLIErrorGuidance.formatLocalizedErrorLine(
                        causeKey: causeKey,
                        args: effectiveCauseArgs,
                        languagePreference: cachedLanguage,
                        fastInMemory: true
                    ) + "\n"
                }
            }
            var fastReport: String? = nil
            if effectiveExitCode != 0, let effectiveReportKind, let effectiveStage {
                fastReport = CLIErrorGuidance.summary(
                    kind: effectiveReportKind,
                    stage: effectiveStage,
                    error: effectiveError,
                    reason: effectiveReason,
                    renderingBlocker: effectiveRenderingBlocker,
                    imageFailureCategory: effectiveImageFailureCategory,
                    languagePreference: cachedLanguage,
                    fastInMemory: true,
                    precomputedTimeoutStrings: (fromTimeout && effectiveStage == .timeout) ? cachedTimeoutStrings : nil
                ) + "\n"
            }
            composeAndEmit(exitCode: effectiveExitCode, formattedMessage: fastMsg, formattedReport: fastReport, writeBudget: outputGrace)
            return
        }

        let fallbackMessage: String? = {
            if let existing = effectiveMessage { return existing }
            guard let causeKey = effectiveCauseKey else { return nil }
            return CLIErrorGuidance.formatLocalizedErrorLine(
                causeKey: causeKey,
                args: effectiveCauseArgs,
                languagePreference: cachedLanguage,
                fastInMemory: true
            ) + "\n"
        }()
        let fallbackReport: String? = {
            guard effectiveExitCode != 0, let effectiveReportKind, let effectiveStage else { return nil }
            return CLIErrorGuidance.summary(
                kind: effectiveReportKind,
                stage: effectiveStage,
                error: effectiveError,
                reason: effectiveReason,
                renderingBlocker: effectiveRenderingBlocker,
                imageFailureCategory: effectiveImageFailureCategory,
                languagePreference: cachedLanguage,
                fastInMemory: true
            ) + "\n"
        }()

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let remainingUntilDeadline = capturedDeadlineMonotonic.map { max(0.05, $0 - nowUptime) } ?? max(0.05, timeoutSeconds)
        let formattingBudget = max(
            0.05,
            formattingGraceSecondsForTesting ?? min(remainingUntilDeadline * 0.65, max(0.05, timeoutSeconds * 0.65))
        )
        let effectiveWriteBudget = max(0.05, min(outputGrace, remainingUntilDeadline))

        let formatGateLock = NSLock()
        var formatSettled = false
        let formatDoneSem = DispatchSemaphore(value: 0)
        var formatWatchdog: DispatchSourceTimer?

        let settleFormattingOnce: (Int32, String?, String?) -> Void = { chosenExitCode, chosenMessage, chosenReport in
            formatGateLock.lock()
            guard !formatSettled else {
                formatGateLock.unlock()
                return
            }
            formatSettled = true
            let wd = formatWatchdog
            formatWatchdog = nil
            formatGateLock.unlock()
            wd?.cancel()
            composeAndEmit(
                exitCode: chosenExitCode,
                formattedMessage: chosenMessage,
                formattedReport: chosenReport,
                writeBudget: effectiveWriteBudget
            )
            formatDoneSem.signal()
        }

        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        watchdog.schedule(deadline: .now() + formattingBudget)
        watchdog.setEventHandler {
            settleFormattingOnce(effectiveExitCode, fallbackMessage, fallbackReport)
        }
        formatGateLock.lock()
        formatWatchdog = watchdog
        formatGateLock.unlock()

        stateLock.lock()
        activeFormattingSignalAbort = { signalExitCode in
            settleFormattingOnce(signalExitCode, fallbackMessage, fallbackReport)
        }
        stateLock.unlock()
        watchdog.resume()

        let capturedEffectiveMessage = effectiveMessage
        let capturedCauseKey = effectiveCauseKey
        let capturedCauseArgs = effectiveCauseArgs
        let capturedExitCode = effectiveExitCode
        let capturedReportKind = effectiveReportKind
        let capturedStage = effectiveStage
        let capturedError = effectiveError
        let capturedReason = effectiveReason
        let capturedBlocker = effectiveRenderingBlocker
        let capturedImageCategory = effectiveImageFailureCategory

        DispatchQueue.global(qos: .userInitiated).async {
            var richMessage = capturedEffectiveMessage
            if richMessage == nil, let causeKey = capturedCauseKey {
                richMessage = CLIErrorGuidance.formatLocalizedErrorLine(
                    causeKey: causeKey,
                    args: capturedCauseArgs,
                    languagePreference: cachedLanguage,
                    fastInMemory: false
                ) + "\n"
            }
            var richReport: String? = nil
            if capturedExitCode != 0, let capturedReportKind, let capturedStage {
                richReport = CLIErrorGuidance.summary(
                    kind: capturedReportKind,
                    stage: capturedStage,
                    error: capturedError,
                    reason: capturedReason,
                    renderingBlocker: capturedBlocker,
                    imageFailureCategory: capturedImageCategory,
                    languagePreference: cachedLanguage,
                    fastInMemory: false
                ) + "\n"
            }
            settleFormattingOnce(capturedExitCode, richMessage, richReport)
        }
        _ = formatDoneSem.wait(timeout: .now() + formattingBudget + effectiveWriteBudget + 0.5)
    }

    var formattingGraceSecondsForTesting: TimeInterval?

    var terminalOutputGraceSecondsForTesting: TimeInterval?
    var terminalOutputWriterForTesting: ((String, Bool) -> Void)?
    internal var terminalStdoutFDForTesting: Int32?
    internal var terminalStderrFDForTesting: Int32?
    private var pendingCompletenessWarning: String?
    private var pendingCompletenessStatus: CLIErrorGuidance.TSVCompletenessStatus?

    internal func recordTSVCompletenessStatusForTesting(
        statusValue: Any?,
        evaluationError: Error?,
        byteTruncated: Bool,
        languagePreference: String? = nil
    ) {
        let status = CLIErrorGuidance.evaluateTSVCompleteness(
            statusValue: statusValue,
            evaluationError: evaluationError,
            byteTruncated: byteTruncated
        )
        let warning = CLIErrorGuidance.evaluateTSVStatusWarning(
            statusValue: statusValue,
            evaluationError: evaluationError,
            byteTruncated: byteTruncated,
            languagePreference: languagePreference
        )
        stateLock.lock()
        pendingCompletenessStatus = status
        pendingCompletenessWarning = warning
        stateLock.unlock()
    }

    internal func finishSuccessForTesting(message: String = "✅ PDF exported to: /tmp/out.pdf\n") {
        finishOnce(exitCode: 0, message: message, toStdout: true, fromPrintCompletion: true)
    }

    internal func emitFailureForTesting(message: String, exitCode: Int32) {
        finishOnce(exitCode: exitCode, message: message, toStdout: false, fromPrintCompletion: false)
    }

    /// Bounds terminal stdout/stderr writes behind an independent monotonic deadline so an unread
    /// full pipe can NEVER hang CLI exit after PDF publication or timeout has settled (H17-11, H23-13).
    private func emitTerminalOutputAndExit(
        exitCode: Int32,
        message: String?,
        messageToStdout: Bool,
        report: String?,
        requireCompletenessDelivery: Bool = false,
        budgetSeconds: TimeInterval
    ) {
        let exitLock = NSLock()
        var didExit = false
        var stderrDelivered = !requireCompletenessDelivery
        var stdoutDelivered = !requireCompletenessDelivery
        let exitCompleted = DispatchSemaphore(value: 0)
        let invokeExitOnce: (Bool) -> Void = { [exitHandler] _ in
            exitLock.lock()
            guard !didExit else {
                exitLock.unlock()
                return
            }
            didExit = true
            let resolvedCode: Int32 = (exitCode == 0 && requireCompletenessDelivery && (!stderrDelivered || !stdoutDelivered)) ? 74 : exitCode
            exitLock.unlock()
            exitHandler(resolvedCode)
            exitCompleted.signal()
        }

        let writeFD: (String, Bool) -> Bool = { [weak self] text, toStdout in
            if let hook = self?.terminalOutputWriterForTesting {
                hook(text, toStdout)
                return true
            }
            let fd = toStdout
                ? (self?.terminalStdoutFDForTesting ?? STDOUT_FILENO)
                : (self?.terminalStderrFDForTesting ?? STDERR_FILENO)
            return CLITerminalIO.writeBounded(Data(text.utf8), to: fd, budgetSeconds: max(0.05, budgetSeconds))
        }

        // Fast synchronous path ONLY when unit test hooks replace stdio without a blocking writer override.
        if terminalOutputWriterForTesting == nil && (messageOutputHandlerForTesting != nil || reportOutputHandlerForTesting != nil) {
            if let message {
                if let hook = messageOutputHandlerForTesting {
                    hook(message)
                    if messageToStdout { exitLock.lock(); stdoutDelivered = true; exitLock.unlock() }
                } else {
                    let ok = writeFD(message, messageToStdout)
                    if messageToStdout { exitLock.lock(); stdoutDelivered = ok; exitLock.unlock() }
                }
            }
            if let report {
                if let hook = reportOutputHandlerForTesting {
                    hook(report)
                    exitLock.lock(); stderrDelivered = true; exitLock.unlock()
                } else {
                    let ok = writeFD(report, false)
                    exitLock.lock(); stderrDelivered = ok; exitLock.unlock()
                }
            }
            invokeExitOnce(false)
            return
        }

        // H22-29, H24-34: Serialize all stderr output (in-flight progress and terminal record)
        // through `stderrOrderQueue` so an in-flight progress line can NEVER interleave inside the
        // terminal diagnostic URL or multi-byte UTF-8 text, while keeping stdout independent.
        let stdoutPayload: String? = messageToStdout ? message : nil
        let stderrPayload: String?
        if messageToStdout {
            stderrPayload = report
        } else {
            switch (message, report) {
            case let (m?, r?): stderrPayload = m + r
            case let (m?, nil): stderrPayload = m
            case let (nil, r?): stderrPayload = r
            case (nil, nil): stderrPayload = nil
            }
        }
        if stderrPayload == nil {
            exitLock.lock(); stderrDelivered = true; exitLock.unlock()
        }
        if stdoutPayload == nil {
            exitLock.lock(); stdoutDelivered = true; exitLock.unlock()
        }

        let outputGroup = DispatchGroup()
        let boundedBudget = max(0.05, budgetSeconds)
        let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        watchdog.schedule(deadline: .now() + boundedBudget)
        watchdog.setEventHandler {
            invokeExitOnce(true)
        }
        watchdog.resume()

        if let stderrPayload {
            outputGroup.enter()
            stderrOrderQueue.async {
                defer { outputGroup.leave() }
                let ok = writeFD(stderrPayload, false)
                exitLock.lock()
                stderrDelivered = ok
                exitLock.unlock()
            }
        }
        if let stdoutPayload {
            outputGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { outputGroup.leave() }
                let ok = writeFD(stdoutPayload, true)
                exitLock.lock()
                stdoutDelivered = ok
                exitLock.unlock()
            }
        }
        let waitResult = outputGroup.wait(timeout: .now() + boundedBudget)
        watchdog.cancel()
        invokeExitOnce(waitResult == .timedOut)
        _ = exitCompleted.wait(timeout: .now() + 1.0)
    }

    private func forceFinishStalledCommit(exitCode: Int32) {
        stateLock.lock()
        guard !finished else {
            stateLock.unlock()
            return
        }
        // Check if the commit actually finished right before our watchdog fired!
        if let settledResult = activePrintArbiter?.completedResult {
            let cachedSuccessFormat = precomputedTimeoutStrings?.pdfExportedSuccessFormat
                ?? CLIErrorGuidance.pdfExportedSuccessFallbackFormat
            let outPath = outputURL.path
            stateLock.unlock()
            if settledResult.succeeded {
                finishOnce(
                    exitCode: 0,
                    message: String(format: cachedSuccessFormat, outPath) + "\n",
                    toStdout: true,
                    fromPrintCompletion: true
                )
            } else if let conflict = settledResult.preservedConflict {
                finishOnce(
                    exitCode: 1,
                    reportKind: .exportPDF,
                    stage: .printPDF,
                    fromPrintCompletion: true,
                    preservedConflict: conflict
                )
            } else {
                finishOnce(
                    exitCode: 1,
                    localizedCauseKey: "PDF file could not be created at %@.",
                    localizedCauseArgs: [outPath],
                    reportKind: .exportPDF,
                    stage: .printPDF,
                    fromPrintCompletion: true
                )
            }
            return
        }
        finished = true
        let timer = deadlineTimer
        deadlineTimer = nil
        let commitTimer = commitWatchdogTimer
        commitWatchdogTimer = nil
        let signals = signalSources
        signalSources = []
        cancelActivePrint = nil
        activePrintArbiter = nil
        let cachedLanguage = loadedRenderingPreferences?.uiLanguage ?? "unknown"
        let cachedTimeoutStrings = precomputedTimeoutStrings
        let outputGrace = terminalOutputGraceSecondsForTesting ?? min(2.0, max(0.25, timeoutSeconds / 4.0))
        // H22-30: Drain any already-captured TSV completeness warning so an indeterminate commit
        // timeout still warns the user if the PDF on disk represents a partial preview.
        let completenessWarning = pendingCompletenessWarning
        pendingCompletenessWarning = nil
        stateLock.unlock()

        timer?.cancel()
        commitTimer?.cancel()
        for src in signals { src.cancel() }
        let stalledLine = (cachedTimeoutStrings?.commitTimeoutHeadline
            ?? CLIErrorGuidance.formatLocalizedErrorLine(
                causeKey: CLIErrorGuidance.commitTimeoutCauseKey,
                languagePreference: cachedLanguage,
                fastInMemory: true
            )) + "\n"
        let formatted = CLIErrorGuidance.summary(
            kind: .exportPDF,
            stage: .timeout,
            languagePreference: cachedLanguage,
            fastInMemory: true,
            precomputedTimeoutStrings: cachedTimeoutStrings,
            isCommitPublicationTimeout: true
        ) + "\n"
        let finalReport = (completenessWarning ?? "") + formatted
        emitTerminalOutputAndExit(
            exitCode: exitCode,
            message: stalledLine,
            messageToStdout: false,
            report: finalReport,
            budgetSeconds: outputGrace
        )
    }

    private var signalSources: [DispatchSourceSignal] = []

    /// Routes catchable termination signals (`SIGINT`, `SIGTERM`) through the shared arbiter so
    /// pre-commit staging `.flux-pdf-*` files are cleaned up within bounded grace while an already
    /// claimed atomic commit is allowed to finish cleanly (H10-13).
    func installTerminationSignalHandlers() {
        stateLock.lock()
        guard !finished, signalSources.isEmpty else {
            stateLock.unlock()
            return
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        var installed: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            let exitCode: Int32 = (sig == SIGINT) ? 130 : 143
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let formattingAbort = self.activeFormattingSignalAbort
                self.stateLock.unlock()
                if let formattingAbort {
                    formattingAbort(exitCode)
                } else {
                    self.finishOnce(
                        exitCode: exitCode,
                        message: nil,
                        fromTimeout: true
                    )
                }
            }
            installed.append(source)
        }
        signalSources = installed
        stateLock.unlock()
        for src in installed { src.resume() }
    }

    func armWallClockDeadline() {
        stateLock.lock()
        guard !finished, deadlineTimer == nil else {
            stateLock.unlock()
            return
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        exportDeadlineMonotonic = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler { [weak self] in
            self?.finishOnce(
                exitCode: 1,
                localizedCauseKey: CLIErrorGuidance.pdfExportTimedOutCauseKey,
                reportKind: .exportPDF,
                stage: .timeout,
                fromTimeout: true
            )
        }
        deadlineTimer = timer
        stateLock.unlock()
        timer.resume()
    }

    func run() {
        // Ensure wall-clock timeout is armed on an independent queue BEFORE any path/filesystem I/O.
        armWallClockDeadline()

        let inputPath = rawInputPath
        let outputPath = rawOutputPath
        let cwdProvider = currentDirectoryProvider
        let pathHook = beforePathResolutionHook
        let prefsProvider = renderingPreferencesProvider
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Read non-migrating preferences on the worker queue AFTER the wall-clock timer is armed (H8-08, H8-09).
            let prefs = prefsProvider()
            guard let self, !self.isFinished() else { return }
            // Precompute localized timeout guidance & labels BEFORE potentially stalling path I/O
            // so a filesystem timeout preserves the user's selected UI language without touching disk (H13-25).
            let precomputed = CLIErrorGuidance.precomputeTimeoutStrings(languagePreference: prefs.uiLanguage)
            self.stateLock.lock()
            self.loadedRenderingPreferences = prefs
            self.precomputedTimeoutStrings = precomputed
            self.stateLock.unlock()
            pathHook?()
            guard !self.isFinished() else { return }

            if let outputPath, outputPath.isEmpty {
                self.handleValidationFailure(.emptyPath)
                return
            }
            // H-11: Resolve working directory ONLY on the bounded worker queue and ONLY when a
            // relative input or output path actually requires it (fast-pathing absolute arguments).
            let needsCWD = !inputPath.hasPrefix("/") || (outputPath.map { !$0.hasPrefix("/") } ?? false)
            let cwd = needsCWD ? cwdProvider() : "/"
            guard !self.isFinished() else { return }
            let rawInputAbs = DocumentOpenSupport.rawAbsolutePath(inputPath, relativeTo: cwd)
            let rawInput = URL(fileURLWithPath: rawInputAbs, isDirectory: false)
            let initialOutput = outputPath.map {
                URL(fileURLWithPath: DocumentOpenSupport.rawAbsolutePath($0, relativeTo: cwd), isDirectory: false)
            } ?? rawInput.deletingPathExtension().appendingPathExtension("pdf")
            self.stateLock.lock()
            self.resolvedCurrentDirectory = cwd
            self.rawInputURL = rawInput
            self.outputURL = initialOutput
            self.stateLock.unlock()

            if let outputPath {
                let rawOutAbs = DocumentOpenSupport.rawAbsolutePath(outputPath, relativeTo: cwd)
                if rawInputAbs == rawOutAbs {
                    self.handleValidationFailure(.outputEqualsInput)
                    return
                }
            }

            let resolved: URL
            switch DocumentOpenSupport.resolveRawPathForOpening(inputPath, relativeTo: cwd) {
            case .success(let url):
                resolved = url
            case .failure(let error):
                let kind = DocumentOpenSupport.failureKind(for: error)
                let reason = DocumentOpenSupport.failureReason(for: error, url: rawInput)
                self.finishOnce(
                    exitCode: 1,
                    localizedCauseKey: "Cannot open input (%@).",
                    localizedCauseArgs: [kind.rawValue],
                    reportKind: kind,
                    stage: .resolveInput,
                    error: error,
                    reason: reason
                )
                return
            }

            let resolvedOutput: URL
            switch Self.resolveOutputDestination(
                rawOutputPath: outputPath,
                resolvedInputURL: resolved,
                currentDirectory: cwd
            ) {
            case .success(let url):
                resolvedOutput = url
            case .failure(let validationError):
                self.handleValidationFailure(validationError)
                return
            }

            if let validationError = Self.validateOutputDestination(
                rawInputURL: rawInput,
                resolvedInputURL: resolved,
                outputURL: resolvedOutput
            ) {
                self.handleValidationFailure(validationError)
                return
            }

            // H26-09: Capture the destination's existence/revision baseline immediately after
            // initial output validation on the I/O worker so an independent newer PDF created
            // while this export renders is never silently overwritten.
            let capturedOutputExpectation = DestinationExpectation.capture(at: resolvedOutput)

            let content: String
            let truncated: Bool
            let identity: FileIdentity?
            do {
                // Read on one open descriptor with pre/post `fstat` and path revision validation,
                // retrying briefly on concurrent in-place rewrites and binding protection to the
                // exact read descriptor identity so torn mixtures are never exported (H10-12).
                var attempt = 0
                let maxAttempts = 3
                var readContent: String?
                var readTruncated = false
                var readIdentity: FileIdentity?
                while attempt < maxAttempts {
                    attempt += 1
                    if self.isFinished() { return }
                    if resolved.pathExtension.lowercased() == "tsv" {
                        let previewResult = try PreviewFileReader.readWithRevision(resolved)
                        if !previewResult.changedDuringRead {
                            readContent = previewResult.snapshot.content
                            readTruncated = previewResult.snapshot.isTruncated
                            readIdentity = previewResult.fileRevision.identity
                            break
                        }
                    } else {
                        let readResult = try BoundedFileReader.readWithRevision(
                            resolved,
                            maxBytes: BoundedFileReader.documentLimit,
                            rejectSymlink: false
                        )
                        if !readResult.changedDuringRead {
                            let text = try DocumentTextDecoder.decode(readResult.data).text
                            readContent = PreviewFileReader.wrapMermaidIfNeeded(text, for: resolved)
                            readTruncated = false
                            readIdentity = readResult.revision.identity
                            break
                        }
                    }
                    if attempt < maxAttempts {
                        Thread.sleep(forTimeInterval: 0.025)
                    }
                }
                guard let finalContent = readContent else {
                    self.finishOnce(
                        exitCode: 1,
                        localizedCauseKey: "Input file changed while reading.",
                        reportKind: .fileRead,
                        stage: .readInput,
                        error: CocoaError(.fileReadCorruptFile),
                        reason: .operationFailed
                    )
                    return
                }
                content = finalContent
                truncated = readTruncated
                identity = readIdentity
            } catch let revError as BoundedFileReader.ReadWithRevisionError {
                let error = revError.underlying
                let kind = DocumentOpenSupport.failureKind(for: error)
                let reason = DocumentOpenSupport.failureReason(for: error, url: resolved)
                self.finishOnce(
                    exitCode: 1,
                    localizedCauseKey: "Cannot read input (%@).",
                    localizedCauseArgs: [kind.rawValue],
                    reportKind: kind,
                    stage: .readInput,
                    error: error,
                    reason: reason
                )
                return
            } catch {
                let kind = DocumentOpenSupport.failureKind(for: error)
                let reason = DocumentOpenSupport.failureReason(for: error, url: resolved)
                self.finishOnce(
                    exitCode: 1,
                    localizedCauseKey: "Cannot read input (%@).",
                    localizedCauseArgs: [kind.rawValue],
                    reportKind: kind,
                    stage: .readInput,
                    error: error,
                    reason: reason
                )
                return
            }

            if self.isFinished() { return }

            let analysis = Self.analyzeImagesForExport(
                fileURL: resolved,
                content: content,
                shouldCancel: { [weak self] in self?.isFinished() ?? true }
            )

            if self.isFinished() { return }

            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isFinished() else { return }
                LocalizationManager.bootstrapInProcess(initialPreference: prefs.uiLanguage)
                self.resolvedInputURL = resolved
                self.outputURL = resolvedOutput
                self.inputIdentity = identity
                self.outputDestinationExpectation = capturedOutputExpectation
                self.loadedContent = content
                self.loadedTruncated = truncated
                self.imageAnalysis = analysis
                self.setupWebView()
                self.loadRenderer()
            }
        }
    }

    private func handleValidationFailure(_ validationError: CLIPathValidationError) {
        switch validationError {
        case .outputEqualsInput:
            finishOnce(
                exitCode: 1,
                localizedCauseKey: "Output path must not overwrite the input file.",
                reportKind: .exportPDF,
                stage: .validateArguments
            )
        case .outputIsDirectory:
            finishOnce(
                exitCode: 1,
                localizedCauseKey: "Output path is a directory.",
                reportKind: .exportPDF,
                stage: .validateArguments
            )
        case .emptyPath:
            finishOnce(
                exitCode: 1,
                localizedCauseKey: "Output path is empty.",
                reportKind: .exportPDF,
                stage: .validateArguments
            )
        case .invalidOutputParent(let posixErr):
            finishOnce(
                exitCode: 1,
                localizedCauseKey: "Output parent directory is missing or inaccessible.",
                reportKind: .exportPDF,
                stage: .printPDF,
                error: NSError(domain: NSPOSIXErrorDomain, code: Int(posixErr))
            )
        }
    }

    /// Shared CLI image analysis entry point used by both live export and regression tests (T-F20).
    static func analyzeImagesForExport(
        fileURL: URL,
        content: String,
        shouldCancel: @escaping () -> Bool = { false }
    ) -> MarkdownImageDataCollector.AnalysisResult? {
        if fileURL.pathExtension.lowercased() == "tsv" {
            return nil
        }
        return MarkdownImageDataCollector.analyze(
            from: fileURL,
            content: content,
            limits: .hostApp,
            inlineFileExtensions: ["svg"],
            includeInlinePayload: true,
            absoluteImageFolders: [fileURL.deletingLastPathComponent()],
            shouldCancel: shouldCancel
        )
    }

    /// Shared `LocalSchemeHandler` configuration used by both live export and regression tests (T-F20).
    static func makeConfiguredLocalSchemeHandler(
        analysis: MarkdownImageDataCollector.AnalysisResult?,
        inputURL: URL?
    ) -> LocalSchemeHandler {
        let handler = LocalSchemeHandler()
        handler.limits = .hostApp
        if let analysis {
            handler.setAuthorizedResources(
                analysis.authorizedResources,
                baseDirectory: analysis.canonicalBaseDirectory,
                prefixAliases: analysis.prefixAliases
            )
        } else if let inputURL {
            handler.setAuthorizedResources([], baseDirectory: inputURL.deletingLastPathComponent())
        }
        return handler
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.add(self, name: "logger")
        config.userContentController = ucc

        let handler = Self.makeConfiguredLocalSchemeHandler(analysis: imageAnalysis, inputURL: resolvedInputURL)
        localSchemeHandler = handler
        config.setURLSchemeHandler(handler, forURLScheme: "local-md")

        if let rendererHandler = RendererBundleSchemeHandler(bundle: rendererBundleForTesting ?? .main) {
            config.setURLSchemeHandler(rendererHandler, forURLScheme: RendererBundleSchemeHandler.scheme)
            rendererBundleSchemeHandler = rendererHandler
        }

        let renderWidth: CGFloat = 595.28
        let renderHeight: CGFloat = 1200

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: renderWidth, height: renderHeight),
                             configuration: config)
        view.appearance = NSAppearance(named: .aqua)
        view.navigationDelegate = self
        webView = view

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: renderWidth, height: renderHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.contentView = view
        window.orderBack(nil)
        offscreenWindow = window
    }

    private static let ignoreSigpipeOnce: Void = {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
    }()
    private let progressOutputLock = NSLock()
    private var progressWriteInFlight = false
    /// Single ordered serial queue shared by progress lines and terminal stderr diagnostics so
    /// an in-flight progress write can never split the final diagnostic record (H24-34).
    private let stderrOrderQueue = DispatchQueue(label: "com.xykong.Markdown.CLITerminalStderr", qos: .userInitiated)
    internal var progressStderrFDForTesting: Int32?
    internal func drainProgressOutputForTesting() {
        stderrOrderQueue.sync {}
    }

    /// Writes CLI progress lines to stderr off the main thread without ever blocking WebKit,
    /// terminating on SIGPIPE if stderr is closed, writing after terminal settlement starts,
    /// interleaving with terminal diagnostics, or accumulating unbounded queues (H19-16, H22-29, H24-34).
    internal func writeProgressToStderrBestEffort(_ text: String) {
        guard !isFinished() else { return }
        if let hook = terminalOutputWriterForTesting {
            hook(text, false)
            return
        }
        CLITerminalIO.installPipePolicy()
        progressOutputLock.lock()
        guard !progressWriteInFlight else {
            progressOutputLock.unlock()
            return
        }
        progressWriteInFlight = true
        progressOutputLock.unlock()
        let targetFD = progressStderrFDForTesting ?? STDERR_FILENO
        stderrOrderQueue.async { [weak self] in
            defer {
                if let self {
                    self.progressOutputLock.lock()
                    self.progressWriteInFlight = false
                    self.progressOutputLock.unlock()
                }
            }
            guard let self, !self.isFinished() else { return }
            _ = CLITerminalIO.writeBounded(
                Data(text.utf8),
                to: targetFD,
                budgetSeconds: 0.25,
                shouldCancelBeforeFirstByte: { [weak self] in self?.isFinished() ?? true }
            )
        }
    }

    private func loadRenderer() {
        guard rendererBundleSchemeHandler != nil, let webView else {
            finishOnce(
                exitCode: 1,
                localizedCauseKey: "Renderer index.html was not found in the application bundle.",
                reportKind: .rendererResources,
                stage: .loadRenderer
            )
            return
        }
        let url = RendererBundleSchemeHandler.rendererURL()
        stateLock.lock()
        let lang = loadedRenderingPreferences?.uiLanguage ?? "unknown"
        stateLock.unlock()
        let loadingLine = CLIErrorGuidance.localized("Loading renderer…", languagePreference: lang)
        writeProgressToStderrBestEffort(loadingLine + "\n")
        webView.load(URLRequest(url: url))
    }

    private func renderAndExport() {
        guard let inputURL = resolvedInputURL, let webView else { return }
        let content = loadedContent
        guard let contentData = try? JSONSerialization.data(withJSONObject: [content]),
              let jsonArray = String(data: contentData, encoding: .utf8) else {
            finishOnce(
                exitCode: 1,
                localizedCauseKey: "Could not encode document content for rendering.",
                reportKind: .renderer,
                stage: .renderDocument
            )
            return
        }
        let safeArg = String(jsonArray.dropFirst().dropLast())

        // Use the immutable non-migrating snapshot captured in `run()` so CLI export never creates
        // or migrates the writable preference store (H8-08).
        stateLock.lock()
        let pref = loadedRenderingPreferences ?? renderingPreferencesProvider()
        stateLock.unlock()
        let fontSize = pref.fontSize
        var options: [String: Any] = [
            "context": "app",
            "baseUrl": imageAnalysis?.canonicalBaseDirectory.path ?? inputURL.deletingLastPathComponent().path,
            "theme": "light",
            "fontSize": fontSize,
            "codeHighlightTheme": pref.codeHighlightTheme,
            "enableMermaid": pref.enableMermaid,
            "enableKatex": pref.enableKatex,
            "enableEmoji": pref.enableEmoji,
            "enableTypst": pref.enableTypst,
            "collapseBlockquotes": pref.collapseBlockquotesByDefault,
            "showLineNumbers": pref.showLineNumbers,
            "showCopyButtons": false,
            "uiLanguage": pref.uiLanguage,
        ]
        if inputURL.pathExtension.lowercased() == "tsv" {
            options["format"] = "tsv"
            options["isTruncated"] = loadedTruncated
        } else if let payload = imageAnalysis?.inlinePayload, !payload.isEmpty {
            options["imageAssets"] = payload.assets
            options["imageAliases"] = payload.aliases
        }
        guard let optData = try? JSONSerialization.data(withJSONObject: options),
              let optJson = String(data: optData, encoding: .utf8) else {
            finishOnce(
                exitCode: 1,
                localizedCauseKey: "Could not encode rendering options.",
                reportKind: .renderer,
                stage: .renderDocument
            )
            return
        }

        let js = "await window.renderMarkdown(\(safeArg), \(optJson));\n" + RendererExportPreparation.pdfScript
        webView.callAsyncJavaScript(js, arguments: ["fontSize": fontSize], in: nil, in: .page) { [weak self] result in
            guard let self, !self.isFinished() else { return }
            switch result {
            case .failure(let error):
                let nsError = error as NSError
                os_log("CLIExporter render failed (domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                self.finishOnce(
                    exitCode: 1,
                    localizedCauseKey: "Export rendering failed.",
                    reportKind: .renderer,
                    stage: .renderDocument,
                    error: error
                )
            case .success(let value):
                switch RendererExportPreparation.decode(value) {
                case .ready:
                    if inputURL.pathExtension.lowercased() == "tsv" {
                        webView.evaluateJavaScript("typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;") { [weak self] statusVal, statusErr in
                            guard let self, !self.isFinished() else { return }
                            let status = CLIErrorGuidance.evaluateTSVCompleteness(
                                statusValue: statusVal,
                                evaluationError: statusErr,
                                byteTruncated: self.loadedTruncated
                            )
                            if let warning = CLIErrorGuidance.evaluateTSVStatusWarning(
                                statusValue: statusVal,
                                evaluationError: statusErr,
                                byteTruncated: self.loadedTruncated,
                                languagePreference: pref.uiLanguage
                            ) {
                                // Retain completeness status & warning for the bounded terminal output
                                // path so a busy best-effort progress pipe can never discard it (H20-12, H25-24).
                                self.stateLock.lock()
                                self.pendingCompletenessStatus = status
                                self.pendingCompletenessWarning = warning
                                self.stateLock.unlock()
                            }
                            let capturingLine = CLIErrorGuidance.localized("Capturing PDF…", languagePreference: pref.uiLanguage)
                            self.writeProgressToStderrBestEffort(capturingLine + "\n")
                            DispatchQueue.main.async {
                                self.runPrintOperation()
                            }
                        }
                    } else {
                        let capturingLine = CLIErrorGuidance.localized("Capturing PDF…", languagePreference: pref.uiLanguage)
                        self.writeProgressToStderrBestEffort(capturingLine + "\n")
                        DispatchQueue.main.async {
                            self.runPrintOperation()
                        }
                    }
                case .mathematics:
                    self.finishOnce(
                        exitCode: 1,
                        localizedCauseKey: "Export blocked by mathematics rendering error in document.",
                        reportKind: .exportPDF,
                        stage: .prepareExport,
                        renderingBlocker: .math
                    )
                case .diagram(let engine):
                    self.finishOnce(
                        exitCode: 1,
                        localizedCauseKey: "Export blocked by diagram rendering error in document.",
                        reportKind: .exportPDF,
                        stage: .prepareExport,
                        renderingBlocker: DiagramBlockerEngine.failureKind(for: engine)
                    )
                case .image(let details):
                    self.finishOnce(
                        exitCode: 1,
                        localizedCauseKey: "Export blocked by an image that could not be loaded.",
                        reportKind: .exportPDF,
                        stage: .prepareExport,
                        renderingBlocker: .images,
                        imageFailureCategory: details?.category
                    )
                case .frontmatterTruncated:
                    self.finishOnce(
                        exitCode: 1,
                        localizedCauseKey: "YAML front matter is too large to export completely. Open the source to reduce it before exporting.",
                        reportKind: .exportPDF,
                        stage: .prepareExport,
                        renderingBlocker: .renderer
                    )
                case .timeout:
                    self.finishOnce(
                        exitCode: 1,
                        localizedCauseKey: "Export preparation timed out.",
                        reportKind: .exportPDF,
                        stage: .timeout,
                        renderingBlocker: .renderer
                    )
                case .renderFailed:
                    self.finishOnce(
                        exitCode: 1,
                        localizedCauseKey: "Document failed to render cleanly and cannot be exported.",
                        reportKind: .renderer,
                        stage: .renderDocument
                    )
                case .readyPackage, .none:
                    self.finishOnce(
                        exitCode: 1,
                        localizedCauseKey: "Unexpected export readiness response.",
                        reportKind: .exportPDF,
                        stage: .prepareExport
                    )
                }
            }
        }
    }

    private func runPrintOperation() {
        guard !isFinished(), let webView, let offscreenWindow else { return }
        let a4PaperSize = NSSize(width: 595.0, height: 842.0)
        offscreenWindow.setContentSize(a4PaperSize)
        webView.frame = NSRect(origin: .zero, size: a4PaperSize)

        let protectedURLs = [rawInputURL] + (resolvedInputURL.map { [$0] } ?? [])
        let capturedOutputURL = outputURL
        let sharedArbiter = PDFPublicationArbiter()
        let settlePrintResult: (PDFPublicationArbiter.TerminalResult) -> Void = { [weak self] result in
            guard let self else { return }
            if result.succeeded {
                self.stateLock.lock()
                let cachedFmt = self.precomputedTimeoutStrings?.pdfExportedSuccessFormat
                    ?? CLIErrorGuidance.pdfExportedSuccessFallbackFormat
                self.stateLock.unlock()
                self.finishOnce(
                    exitCode: 0,
                    message: String(format: cachedFmt, capturedOutputURL.path) + "\n",
                    toStdout: true,
                    fromPrintCompletion: true
                )
            } else if let conflict = result.preservedConflict {
                self.finishOnce(
                    exitCode: 1,
                    reportKind: .exportPDF,
                    stage: .printPDF,
                    fromPrintCompletion: true,
                    preservedConflict: conflict
                )
            } else {
                self.finishOnce(
                    exitCode: 1,
                    localizedCauseKey: "PDF file could not be created at %@.",
                    localizedCauseArgs: [capturedOutputURL.path],
                    reportKind: .exportPDF,
                    stage: .printPDF,
                    fromPrintCompletion: true
                )
            }
        }
        var mainPreservedConflict: PDFPublicationArbiter.PreservedConflict? = nil
        _ = WebRendererHost.exportPDF(
            from: webView,
            in: offscreenWindow,
            to: capturedOutputURL,
            paperSize: a4PaperSize,
            protectedInputURLs: protectedURLs,
            protectedInputIdentity: inputIdentity,
            arbiter: sharedArbiter,
            destinationExpectation: outputDestinationExpectation,
            onRunnerCreatedWithCleanupCompletion: { [weak self] cancelPrint in
                guard let self else {
                    cancelPrint {}
                    return
                }
                self.stateLock.lock()
                let alreadyFinished = self.finished
                if !alreadyFinished {
                    self.activePrintArbiter = sharedArbiter
                    self.cancelActivePrint = cancelPrint
                }
                self.stateLock.unlock()
                if alreadyFinished {
                    cancelPrint {}
                }
            },
            onCommitResultSettledOffMain: settlePrintResult,
            onPreservedConflict: { url, isHidden in
                mainPreservedConflict = PDFPublicationArbiter.PreservedConflict(url: url, isHidden: isHidden)
            },
            completion: { success in
                let conflict = success ? nil : (mainPreservedConflict ?? sharedArbiter.completedPreservedConflict)
                settlePrintResult(PDFPublicationArbiter.TerminalResult(succeeded: success, preservedConflict: conflict))
            }
        )
    }

    /// Exposed internally for testing unified timeout/commit arbitration with a custom staging cleanup hook (H14, H9-18, H9-19).
    func attachPrintArbiterForTesting(_ arbiter: PDFPublicationArbiter, cancelCleanup: @escaping () -> Void) {
        stateLock.lock()
        activePrintArbiter = arbiter
        cancelActivePrint = { done in
            cancelCleanup()
            done()
        }
        stateLock.unlock()
    }

    func completePrintForTesting(succeeded: Bool) {
        if succeeded {
            finishOnce(exitCode: 0, message: "✅ PDF exported\n", toStdout: true, fromPrintCompletion: true)
        } else {
            finishOnce(exitCode: 1, localizedCauseKey: "PDF file could not be created at %@.", localizedCauseArgs: [outputURL.path], reportKind: .exportPDF, stage: .printPDF, fromPrintCompletion: true)
        }
    }

    func triggerTimeoutForTesting() {
        finishOnce(
            exitCode: 1,
            localizedCauseKey: CLIErrorGuidance.pdfExportTimedOutCauseKey,
            reportKind: .exportPDF,
            stage: .timeout,
            fromTimeout: true
        )
    }
}

extension CLIExporter: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame?.isMainFrame != false,
           let url = navigationAction.request.url,
           url.scheme != RendererBundleSchemeHandler.scheme {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        os_log("CLIExporter: webView didFinish navigation", log: logger, type: .debug)
        if ProcessInfo.processInfo.environment["FLUX_VERBOSE_CLI"] == "1" {
            writeProgressToStderrBestEffort("CLIExporter: webView didFinish navigation\n")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        os_log("CLIExporter navigation failed (domain=%{public}@ code=%ld)", log: logger, type: .error, nsError.domain, nsError.code)
        finishOnce(
            exitCode: 1,
            localizedCauseKey: "Renderer navigation failed.",
            reportKind: .renderer,
            stage: .loadRenderer,
            error: error
        )
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation nav: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        os_log("CLIExporter provisional navigation failed (domain=%{public}@ code=%ld)", log: logger, type: .error, nsError.domain, nsError.code)
        finishOnce(
            exitCode: 1,
            localizedCauseKey: "Renderer provisional navigation failed.",
            reportKind: .renderer,
            stage: .loadRenderer,
            error: error
        )
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishOnce(
            exitCode: 1,
            localizedCauseKey: "WebContent process terminated unexpectedly.",
            reportKind: .renderer,
            stage: .renderDocument
        )
    }
}

extension CLIExporter: WKScriptMessageHandler {
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard RendererBridgePolicy.accepts(message) else { return }
        guard message.name == "logger", let body = message.body as? String else { return }
        os_log("CLIExporter JS: %{private}@", log: logger, type: .debug, body)

        if body == "rendererReady" && !rendererReady {
            rendererReady = true
            renderAndExport()
        }
    }
}

enum CLIErrorGuidance {
    struct PrecomputedStrings {
        let nextStep: String
        let commitTimeoutNextStep: String
        let pdfTimeoutHeadline: String
        let commitTimeoutHeadline: String
        let nextLabel: String
        let reportLabel: String
        let summaryLabel: String
        let pdfExportedSuccessFormat: String
        let preservedConflictHiddenFormat: String
        let preservedConflictVisibleFormat: String
    }

    static let pdfExportTimedOutCauseKey = "PDF export timed out."
    static let commitTimeoutCauseKey = "PDF destination publication timed out; the output file state could not be confirmed."
    static let commitPublicationTimeoutGuidanceKey = "The export timed out while writing the final PDF. Check whether the destination file was created or updated before retrying, or choose a different output path."
    static let pdfExportedSuccessFallbackFormat = "✅ PDF exported to: %@"
    static let preservedConflictHiddenFormatKey = "Error: Another save changed '%1$@' during PDF export and rollback failed. The displaced file was preserved locally in a hidden temporary file at: %2$@\nCopy or move that file to a visible location so you do not lose it."
    static let preservedConflictVisibleFormatKey = "Error: Another save changed '%1$@' during PDF export. The displaced file was preserved locally at: %2$@\nInspect or move that preserved copy as needed."

    static func precomputeTimeoutStrings(languagePreference: String?) -> PrecomputedStrings {
        PrecomputedStrings(
            nextStep: guidanceLine(kind: .exportPDF, stage: .timeout, languagePreference: languagePreference, fastInMemory: false),
            commitTimeoutNextStep: localized(commitPublicationTimeoutGuidanceKey, languagePreference: languagePreference, fastInMemory: false),
            pdfTimeoutHeadline: formatLocalizedErrorLine(causeKey: pdfExportTimedOutCauseKey, languagePreference: languagePreference, fastInMemory: false),
            commitTimeoutHeadline: formatLocalizedErrorLine(causeKey: commitTimeoutCauseKey, languagePreference: languagePreference, fastInMemory: false),
            nextLabel: localized("Next step:", languagePreference: languagePreference, fastInMemory: false),
            reportLabel: localized("Report this problem (review before publishing):", languagePreference: languagePreference, fastInMemory: false),
            summaryLabel: localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference, fastInMemory: false),
            pdfExportedSuccessFormat: localized(pdfExportedSuccessFallbackFormat, languagePreference: languagePreference, fastInMemory: false),
            preservedConflictHiddenFormat: localized(preservedConflictHiddenFormatKey, languagePreference: languagePreference, fastInMemory: false),
            preservedConflictVisibleFormat: localized(preservedConflictVisibleFormatKey, languagePreference: languagePreference, fastInMemory: false)
        )
    }

    /// Formats a localized human-facing CLI error cause headline with typed arguments while
    /// preserving machine-readable flags, stage names, and exit codes separately (H15-21).
    static func formatLocalizedErrorLine(
        causeKey: String,
        args: [String] = [],
        languagePreference: String?,
        fastInMemory: Bool = false
    ) -> String {
        let causeTemplate = localized(causeKey, languagePreference: languagePreference, fastInMemory: fastInMemory)
        let causeText = args.isEmpty
            ? causeTemplate
            : String(format: causeTemplate, arguments: args.map { $0 as CVarArg })
        let prefixTemplate = localized("Error: %@", languagePreference: languagePreference, fastInMemory: fastInMemory)
        return String(format: prefixTemplate, causeText)
    }

    /// Translates structured invocation validation messages emitted by `CLIArgumentRouter.parse`
    /// into the user's selected language across all six supported locales (H15-21).
    static func localizeInvalidInvocationMessage(_ message: String, languagePreference: String?) -> String {
        let missingPrefix = "Missing value for launch option "
        if message.hasPrefix(missingPrefix) {
            let arg = String(message.dropFirst(missingPrefix.count))
            return formatLocalizedErrorLine(causeKey: "Missing value for launch option %@", args: [arg], languagePreference: languagePreference)
        }
        let optionPrefix = "Option "
        let optionSuffix = " requires a mode flag"
        if message.hasPrefix(optionPrefix) && message.hasSuffix(optionSuffix) {
            let flag = String(message.dropFirst(optionPrefix.count).dropLast(optionSuffix.count))
            return formatLocalizedErrorLine(causeKey: "Option %@ requires a mode flag", args: [flag], languagePreference: languagePreference)
        }
        let unknownPrefix = "Unknown option: "
        if message.hasPrefix(unknownPrefix) {
            let rawFlag = String(message.dropFirst(unknownPrefix.count))
            let safeFlag = CLIArgumentRouter.sanitizedUnknownOptionDisplayName(rawFlag)
            return formatLocalizedErrorLine(causeKey: "Unknown option: %@", args: [safeFlag], languagePreference: languagePreference)
        }
        let unexpectedForPrefix = "Unexpected arguments for "
        if message.hasPrefix(unexpectedForPrefix) {
            let flag = String(message.dropFirst(unexpectedForPrefix.count))
            return formatLocalizedErrorLine(causeKey: "Unexpected arguments for %@", args: [flag], languagePreference: languagePreference)
        }
        return formatLocalizedErrorLine(causeKey: message, languagePreference: languagePreference)
    }

    internal static func localized(_ key: String, languagePreference: String?, fastInMemory: Bool = false) -> String {
        LocalizationManager.localizedString(
            key,
            languagePreference: languagePreference,
            fastInMemory: fastInMemory
        )
    }

    static func guidanceLine(
        kind: FailureKind,
        stage: CLIExportStage,
        renderingBlocker: FailureKind? = nil,
        imageFailureCategory: ImageBlockerCategory? = nil,
        languagePreference: String? = nil,
        fastInMemory: Bool = false
    ) -> String {
        let key: String
        if renderingBlocker == .math {
            key = "Fix the mathematics syntax error in the Markdown source before exporting to PDF."
        } else if renderingBlocker == .images, let imageFailureCategory {
            // R46 Host F-09: Reuse the localized remote, embedded, mixed, and local image failure
            // guidance instead of recommending local-only checks for remote or embedded failures.
            switch imageFailureCategory {
            case .remote:
                key = "Some remote images could not be loaded for export. Check the image URLs or network connection, then edit the document or try exporting again."
            case .embedded:
                key = "Some embedded images in the document could not be decoded for export. Edit the document to fix or replace them, then try exporting again."
            case .mixed:
                key = "Some images could not be loaded for export. Review the image sources in the document, then try exporting again."
            case .local:
                key = "Some local images could not be loaded for export. Check that the referenced files exist and edit the paths if needed, then try exporting again."
            }
        } else {
            switch stage {
            case .validateArguments:
                key = "Pass a readable Markdown/TSV input file and a distinct non-directory output PDF path."
            case .resolveInput, .readInput:
                key = "Check that the input file exists, is readable UTF-8/supported text within the 32 MiB limit, and you have permission to read it."
            case .loadRenderer:
                key = "Reinstall FluxMarkdown from https://github.com/xykong/flux-markdown/releases/latest so bundled renderer assets are intact."
            case .renderDocument:
                key = "Verify the document opens in FluxMarkdown without top-level rendering errors, then retry export."
            case .prepareExport:
                key = "Verify all local images, diagrams, and formulas render cleanly before exporting."
            case .timeout:
                key = "The export exceeded the timeout. Check slow network/external volumes or simplify large diagrams, then retry."
            case .printPDF:
                key = "Verify the destination folder exists and is writable, and does not match the input file."
            }
        }
        return localized(key, languagePreference: languagePreference, fastInMemory: fastInMemory)
    }

    /// Test hook overriding `DiagnosticEnvironment.current(languagePreference:)` on non-fastInMemory
    /// paths so tests can simulate a stalled preferences domain during CLI error formatting (H34-04).
    internal static var diagnosticEnvironmentProviderForTesting: ((String?) -> [String: String])?

    static func summary(
        kind: FailureKind,
        stage: CLIExportStage,
        error: Error? = nil,
        reason: IncidentReason? = nil,
        renderingBlocker: FailureKind? = nil,
        imageFailureCategory: ImageBlockerCategory? = nil,
        languagePreference: String? = nil,
        fastInMemory: Bool = false,
        precomputedTimeoutStrings: PrecomputedStrings? = nil,
        isCommitPublicationTimeout: Bool = false
    ) -> String {
        let env = fastInMemory
            ? DiagnosticEnvironment.fastInMemorySnapshot(languagePreference: languagePreference ?? "unknown")
            : (diagnosticEnvironmentProviderForTesting?(languagePreference) ?? DiagnosticEnvironment.current(languagePreference: languagePreference))
        var incident = ErrorIncident(
            kind: kind,
            source: .cli,
            error: error,
            environment: env,
            stage: isCommitPublicationTimeout ? "commit-pdf" : stage.incidentStage
        )
        if let reason {
            incident.reason = reason
        }
        if let renderingBlocker, (kind == .exportPDF || kind == .exportHTML) {
            incident.renderingBlocker = renderingBlocker
        }
        let nextStep: String
        if isCommitPublicationTimeout {
            nextStep = precomputedTimeoutStrings?.commitTimeoutNextStep
                ?? localized(commitPublicationTimeoutGuidanceKey, languagePreference: languagePreference, fastInMemory: fastInMemory)
        } else {
            nextStep = precomputedTimeoutStrings?.nextStep ?? guidanceLine(
                kind: kind,
                stage: stage,
                renderingBlocker: renderingBlocker,
                imageFailureCategory: imageFailureCategory,
                languagePreference: languagePreference,
                fastInMemory: fastInMemory
            )
        }
        let nextLabel = precomputedTimeoutStrings?.nextLabel ?? localized("Next step:", languagePreference: languagePreference, fastInMemory: fastInMemory)
        let reportLabel = precomputedTimeoutStrings?.reportLabel ?? localized("Report this problem (review before publishing):", languagePreference: languagePreference, fastInMemory: fastInMemory)
        let summaryLabel = precomputedTimeoutStrings?.summaryLabel ?? localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference, fastInMemory: fastInMemory)
        return """
        Stage: \(stage.rawValue)
        \(nextLabel) \(nextStep)
        \(reportLabel) \(incident.feedbackURL().absoluteString)
        \(summaryLabel)
        \(incident.report)
        """
    }

    static func printReport(
        kind: FailureKind = .exportPDF,
        stage: CLIExportStage = .printPDF,
        error: Error? = nil,
        reason: IncidentReason? = nil,
        renderingBlocker: FailureKind? = nil,
        languagePreference: String? = nil,
        fastInMemory: Bool = false
    ) {
        fputs(summary(
            kind: kind,
            stage: stage,
            error: error,
            reason: reason,
            renderingBlocker: renderingBlocker,
            languagePreference: languagePreference,
            fastInMemory: fastInMemory
        ) + "\n", stderr)
    }

    /// Formats stderr output for an invalid CLI invocation, attaching localized safe validation
    /// summary and prefilled feedback URL for EVERY rejected CLI invocation without leaking raw
    /// operands into diagnostics (H22, H9-44, H10-29, H13-24).
    static func formatInvalidInvocation(message: String, mode: String?, languagePreference: String? = nil) -> String {
        var lines = [localizeInvalidInvocationMessage(message, languagePreference: languagePreference)]
        if mode == "--export-pdf" {
            lines.append(summary(kind: .exportPDF, stage: .validateArguments, reason: .invalidInput, languagePreference: languagePreference))
        } else if mode == "--repair-quicklook"
                    || mode == "--reconcile-editor-state"
                    || mode == "--quicklook-self-test"
                    || mode == "--quicklook-diagnostics"
                    || mode == "--default-md-state"
                    || mode == "--default-md-roles"
                    || mode == "--register-only" {
            // H34-16 & H-04: Distinguish each rejected Quick Look CLI mode with its own validation
            // stage and mode-specific retry command so reconciliation or self-test argument errors
            // never mislabel the stage as repair or suggest running `--repair-quicklook`.
            let validationStage: String
            let nextStepKey: String
            switch mode {
            case "--reconcile-editor-state":
                validationStage = "reconcile-validate-arguments"
                nextStepKey = "Check the command syntax and retry `FluxMarkdown --reconcile-editor-state <path>` with a readable baseline file."
            case "--quicklook-self-test":
                validationStage = "self-test-validate-arguments"
                nextStepKey = "Check the command syntax and retry `FluxMarkdown --quicklook-self-test` with a valid UUID after `--probe-token` or without the option."
            case "--quicklook-diagnostics":
                validationStage = "diagnostics-validate-arguments"
                nextStepKey = "Check the command syntax and retry `FluxMarkdown --quicklook-diagnostics` with no extra arguments."
            case "--default-md-state":
                validationStage = "default-state-validate-arguments"
                nextStepKey = "Check the command syntax and retry `FluxMarkdown --default-md-state` with no extra arguments."
            case "--default-md-roles":
                validationStage = "default-roles-validate-arguments"
                nextStepKey = "Check the command syntax and retry `FluxMarkdown --default-md-roles` with no extra arguments."
            case "--register-only":
                validationStage = "register-validate-arguments"
                nextStepKey = "Check the command syntax and retry `FluxMarkdown --register-only` with no extra arguments."
            default:
                validationStage = "repair-validate-arguments"
                nextStepKey = "Check the command syntax and retry `FluxMarkdown --repair-quicklook`."
            }
            var incident = ErrorIncident(
                kind: .quickLook,
                source: .cli,
                environment: DiagnosticEnvironment.current(languagePreference: languagePreference),
                stage: validationStage
            )
            incident.reason = .invalidInput
            let nextStep = localized(
                nextStepKey,
                languagePreference: languagePreference
            )
            let nextLabel = localized("Next step:", languagePreference: languagePreference)
            let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
            let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
            lines.append("""
            Stage: \(validationStage)
            \(nextLabel) \(nextStep)
            \(reportLabel) \(incident.feedbackURL().absoluteString)
            \(summaryLabel)
            \(incident.report)
            """)
        } else {
            var incident = ErrorIncident(
                kind: .general,
                source: .cli,
                environment: DiagnosticEnvironment.current(languagePreference: languagePreference),
                stage: "cli-validate-arguments"
            )
            incident.reason = .invalidInput
            let nextStep = localized(
                "Check the command syntax and run `FluxMarkdown --export-pdf <input> <output>`, `--repair-quicklook`, `--quicklook-self-test`, `--quicklook-diagnostics`, `--default-md-state`, or `--register-only`.",
                languagePreference: languagePreference
            )
            let nextLabel = localized("Next step:", languagePreference: languagePreference)
            let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
            let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
            lines.append("""
            Stage: cli-validate-arguments
            \(nextLabel) \(nextStep)
            \(reportLabel) \(incident.feedbackURL().absoluteString)
            \(summaryLabel)
            \(incident.report)
            """)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// H-04: Formats localized, path-free failure guidance and contextual feedback summary for
    /// `--reconcile-editor-state` failures (lock busy, unreadable/malformed baseline, or handler
    /// restoration failure) directing retries back to `--reconcile-editor-state <path>`.
    static func formatReconcileEditorStateFailure(
        stage: String,
        reason: IncidentReason,
        languagePreference: String? = nil
    ) -> String {
        var incident = ErrorIncident(
            kind: .quickLook,
            source: .cli,
            environment: DiagnosticEnvironment.current(languagePreference: languagePreference),
            stage: stage
        )
        incident.reason = reason
        let nextStepKey: String
        switch stage {
        case "reconcile-global-lock-busy":
            nextStepKey = "Another Quick Look repair or editor reconciliation is currently holding the global lock in Application Support. Wait a moment and retry `FluxMarkdown --reconcile-editor-state <path>`."
        case "reconcile-lock-busy":
            nextStepKey = "Another Quick Look repair or editor reconciliation is currently holding the lock. Wait a moment and retry `FluxMarkdown --reconcile-editor-state <path>`."
        case "reconcile-global-lock-failed":
            nextStepKey = "Could not create or open the global Quick Look repair lock in Application Support. Check disk space and permissions in Application Support, then retry `FluxMarkdown --reconcile-editor-state <path>`."
        case "reconcile-lock-failed":
            nextStepKey = "Could not create or open the lock file beside the editor baseline. Check that the folder is writable and no directory or conflicting item exists at the lock path, then retry `FluxMarkdown --reconcile-editor-state <path>`."
        case "reconcile-restore-failed":
            nextStepKey = "Could not restore all default Markdown editor handlers from the baseline. Check your default app settings in Finder and retry `FluxMarkdown --reconcile-editor-state <path>`."
        default:
            nextStepKey = "Could not read or validate the editor baseline file. Check that the file exists, is readable, and contains a valid baseline, then retry `FluxMarkdown --reconcile-editor-state <path>`."
        }
        let nextStep = localized(nextStepKey, languagePreference: languagePreference)
        let nextLabel = localized("Next step:", languagePreference: languagePreference)
        let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
        let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
        return """
        Stage: \(stage)
        \(nextLabel) \(nextStep)
        \(reportLabel) \(incident.feedbackURL().absoluteString)
        \(summaryLabel)
        \(incident.report)
        """ + "\n"
    }

    /// Formats localized validation-stage Quick Look incident guidance for an invalid `--editor-state` JSON snapshot
    /// without echoing the caller-supplied JSON into the diagnostic report (H10-29).
    static func formatInvalidEditorState(languagePreference: String? = nil) -> String {
        var incident = ErrorIncident(
            kind: .quickLook,
            source: .cli,
            environment: DiagnosticEnvironment.current(languagePreference: languagePreference),
            stage: "repair-validate-arguments"
        )
        incident.reason = .invalidInput
        let header = localized(
            "Error: invalid --editor-state value. Expected either a flat JSON object mapping Markdown UTIs (net.daringfireball.markdown, public.markdown, net.ia.markdown) to valid bundle identifiers, or a role-handlers schemaVersion 1 JSON snapshot mapping each UTI to all, viewer, and editor bundle identifiers.",
            languagePreference: languagePreference
        )
        let nextStep = localized(
            "Generate a valid snapshot with `FluxMarkdown --default-md-roles` (recommended when viewer and editor defaults differ) or `FluxMarkdown --default-md-state`, or omit `--editor-state` to preserve the current default editors automatically.",
            languagePreference: languagePreference
        )
        let nextLabel = localized("Next step:", languagePreference: languagePreference)
        let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
        let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
        return """
        \(header)
        Stage: repair-validate-arguments
        \(nextLabel) \(nextStep)
        \(reportLabel) \(incident.feedbackURL().absoluteString)
        \(summaryLabel)
        \(incident.report)

        """
    }

    /// Formats localized guidance when `--default-md-state` or `--default-md-roles` observes a
    /// system handler outside the dotted <=128-byte grammar accepted by `--repair-quicklook` (H24-28, R40 F-10).
    static func formatUnrepresentableEditorState(
        invalidTypes: [String],
        stage: String = "default-md-state-capture",
        languagePreference: String? = nil
    ) -> String {
        var incident = ErrorIncident(
            kind: .quickLook,
            source: .cli,
            environment: DiagnosticEnvironment.current(languagePreference: languagePreference),
            stage: stage
        )
        incident.reason = .invalidInput
        let isRolesCapture = (stage == "default-md-roles-capture")
        let header = localized(
            isRolesCapture
                ? "Error: the current default Markdown handlers cannot be serialized into a valid --default-md-roles snapshot."
                : "Error: the current default Markdown handler cannot be serialized into a valid --editor-state snapshot.",
            languagePreference: languagePreference
        )
        let nextStep = localized(
            isRolesCapture
                ? "Check your default Markdown apps in Finder (Get Info > Open With) and select standard apps before retrying `FluxMarkdown --default-md-roles` or `FluxMarkdown --repair-quicklook`."
                : "Check your default Markdown apps in Finder (Get Info > Open With) and select a standard app before retrying `FluxMarkdown --default-md-state` or `FluxMarkdown --repair-quicklook`.",
            languagePreference: languagePreference
        )
        let nextLabel = localized("Next step:", languagePreference: languagePreference)
        let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
        let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
        let typeList = invalidTypes.joined(separator: ", ")
        return """
        \(header)
        Stage: \(stage) (\(typeList))
        \(nextLabel) \(nextStep)
        \(reportLabel) \(incident.feedbackURL().absoluteString)
        \(summaryLabel)
        \(incident.report)

        """
    }

    /// Shared TSV completeness decision rule reused by BOTH CLI and native window exports (H24-35).
    enum TSVCompletenessStatus: Equatable {
        case complete
        case limited
        case unknown
    }

    static func evaluateTSVCompleteness(
        statusValue: Any?,
        evaluationError: Error?,
        byteTruncated: Bool
    ) -> TSVCompletenessStatus {
        if byteTruncated { return .limited }
        guard evaluationError == nil,
              let statusDict = statusValue as? [String: Any] else {
            return .unknown
        }
        let rawLimited = statusDict["tsvLimited"]
        let rawTruncated = statusDict["tsvTruncated"]
        let limitedBool = QuickLookRegistration.strictBool(rawLimited)
        let truncatedBool = QuickLookRegistration.strictBool(rawTruncated)
        if limitedBool == true || truncatedBool == true {
            return .limited
        }
        let hasAnyFlag = (rawLimited != nil) || (rawTruncated != nil)
        let limitedMalformed = (rawLimited != nil && limitedBool == nil)
        let truncatedMalformed = (rawTruncated != nil && truncatedBool == nil)
        guard hasAnyFlag && !limitedMalformed && !truncatedMalformed else {
            return .unknown
        }
        return .complete
    }

    /// Formats an explicit CLI warning whenever a TSV export produced a limited preview
    /// due to byte truncation (500 KiB), row limit (1,000 rows), or cell budget limits (H7-22, H9-44).
    static func formatTSVPreviewWarning(byteTruncated: Bool, rendererLimited: Bool, languagePreference: String? = nil) -> String? {
        guard byteTruncated || rendererLimited else { return nil }
        return localized(
            "Warning: TSV PDF export is a limited preview (row, cell, or 500 KB limit reached); some rows or cells were omitted.",
            languagePreference: languagePreference
        ) + "\n"
    }

    /// Evaluates the renderer's `lastRenderStatus()` dictionary for TSV exports, surfacing an
    /// explicit warning whenever completeness cannot be verified (missing API, WebKit error, or
    /// malformed reply) instead of treating unavailable status as an unlimited export (H17-27).
    static func evaluateTSVStatusWarning(
        statusValue: Any?,
        evaluationError: Error?,
        byteTruncated: Bool,
        languagePreference: String? = nil
    ) -> String? {
        if byteTruncated {
            return formatTSVPreviewWarning(byteTruncated: true, rendererLimited: false, languagePreference: languagePreference)
        }
        guard evaluationError == nil,
              let statusDict = statusValue as? [String: Any] else {
            return localized(
                "Warning: TSV completeness could not be verified; some rows or cells may be omitted.",
                languagePreference: languagePreference
            ) + "\n"
        }
        let rawLimited = statusDict["tsvLimited"]
        let rawTruncated = statusDict["tsvTruncated"]
        // H22-25: Require genuine CFBoolean values so bridged numeric 0/1 NSNumber cannot silently
        // masquerade as a valid TSV completeness flag.
        let limitedBool = QuickLookRegistration.strictBool(rawLimited)
        let truncatedBool = QuickLookRegistration.strictBool(rawTruncated)
        // Preserve a confirmed positive limit even if a sibling flag is malformed (H21-10).
        if limitedBool == true || truncatedBool == true {
            return formatTSVPreviewWarning(byteTruncated: false, rendererLimited: true, languagePreference: languagePreference)
        }
        // Validate EVERY present flag before concluding the TSV export is complete: a malformed
        // string, numeric 0/1, or null flag paired with `false` must surface the unknown-completeness warning (H21-10, H22-25).
        let hasAnyFlag = (rawLimited != nil) || (rawTruncated != nil)
        let limitedMalformed = (rawLimited != nil && limitedBool == nil)
        let truncatedMalformed = (rawTruncated != nil && truncatedBool == nil)
        guard hasAnyFlag && !limitedMalformed && !truncatedMalformed else {
            return localized(
                "Warning: TSV completeness could not be verified; some rows or cells may be omitted.",
                languagePreference: languagePreference
            ) + "\n"
        }
        return nil
    }

    /// Formats actionable next steps and a prefilled contextual feedback URL for CLI Quick Look repair failures (H6-14, H7-04, H9-44, H22-22, H22-60).
    static func formatQuickLookRepairFailure(result: QuickLookRepairResult, languagePreference: String? = nil) -> String {
        let stage = result.failureStage ?? "repair-failed"
        var incident = ErrorIncident(
            kind: .quickLook,
            source: .cli,
            error: result.primaryErrorCode,
            environment: DiagnosticEnvironment.current(languagePreference: languagePreference),
            stage: stage
        )
        incident.reason = result.failureReason
        let nextStepKey: String
        if result.isBundleInvalid {
            nextStepKey = "Reinstall FluxMarkdown from https://github.com/xykong/flux-markdown/releases/latest so the app bundle and Quick Look extension signature are intact."
        } else if stage == "repair-ledger-lock-busy" {
            nextStepKey = "Another Quick Look repair is currently running or did not finish releasing its lock. Wait a moment and retry `FluxMarkdown --repair-quicklook`."
        } else if stage == "repair-startup-recovery-divergent-election" {
            nextStepKey = "An earlier Quick Look repair did not finish cleanly, and the Quick Look extension is now explicitly disabled in System Settings. Open FluxMarkdown and choose Keep Disabled Setting, or re-enable the extension in System Settings > Login Items & Extensions > Quick Look before retrying `FluxMarkdown --repair-quicklook`."
        } else if stage == "repair-startup-recovery" {
            nextStepKey = "An earlier Quick Look repair did not finish cleanly or its pending recovery record could not be read. Inspect System Settings > Login Items & Extensions > Quick Look, check `FluxMarkdown --quicklook-diagnostics` (pendingRepairLedger), and verify permissions in Application Support before retrying."
        } else if stage == "repair-baseline-unrepresentable" {
            nextStepKey = "One of the current default Markdown app handlers could not be represented safely in the pre-repair recovery record. Check your default Markdown apps in Finder (Get Info > Open With) before retrying `FluxMarkdown --repair-quicklook`."
        } else if stage == "repair-baseline-ledger" || stage == "repair-ledger-lock" {
            nextStepKey = "FluxMarkdown could not save a pre-repair recovery record before modifying Quick Look settings. Check disk space and permissions in Application Support, then retry `FluxMarkdown --repair-quicklook`."
        } else if stage == "repair-commit-ledger" {
            nextStepKey = "Quick Look settings were updated, but FluxMarkdown could not record repair completion on disk. Check disk space and permissions, then retry `FluxMarkdown --repair-quicklook` so settings are not reverted on next launch."
        } else if result.isSignatureInconclusive {
            nextStepKey = "Signature verification did not finish cleanly (codesign timed out or could not launch). Retry `FluxMarkdown --repair-quicklook` once system load settles."
        } else if stage == "extension-election-rollback" {
            nextStepKey = "Quick Look repair failed and could not confirm restoring the previous extension election. Inspect System Settings > Login Items & Extensions > Quick Look instead of re-enabling automatically."
        } else if stage == "extension-election-ledger-retire" {
            nextStepKey = "Quick Look repair restored the extension setting, but could not record that cleanup on disk. Inspect System Settings > Login Items & Extensions > Quick Look before retrying."
        } else if ["preview-order-rollback", "preview-order-readback", "preview-order-unconfirmed", "preview-order-ledger"].contains(stage) {
            nextStepKey = "Quick Look preview-order preferences could not be verified or fully rolled back. Check System Settings > Login Items & Extensions > Quick Look and retry `FluxMarkdown --repair-quicklook`."
        } else {
            nextStepKey = "Retry `FluxMarkdown --repair-quicklook` or run `FluxMarkdown --quicklook-diagnostics` to see which registration step failed."
        }
        let nextStep = localized(nextStepKey, languagePreference: languagePreference)
        let relatedLine: String
        if result.relatedErrorSteps.isEmpty {
            relatedLine = ""
        } else {
            let relatedFmt = localized("Related earlier errors: %@", languagePreference: languagePreference)
            relatedLine = String(format: relatedFmt, result.relatedErrorSteps.joined(separator: ", ")) + "\n"
        }
        let nextLabel = localized("Next step:", languagePreference: languagePreference)
        let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
        let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
        return """
        Stage: \(stage)
        \(relatedLine)\(nextLabel) \(nextStep)
        \(reportLabel) \(incident.feedbackURL().absoluteString)
        \(summaryLabel)
        \(incident.report)

        """
    }

    /// Formats actionable localized next steps and a prefilled incident link for successful CLI
    /// Quick Look repairs that emitted non-fatal warnings (H9-41, H9-44).
    static func formatQuickLookRepairWarnings(result: QuickLookRepairResult, languagePreference: String? = nil) -> String {
        guard !result.warnings.isEmpty else { return "" }
        let stage = result.warningStage ?? "repair-warning"
        var incident = ErrorIncident(
            kind: .quickLook,
            source: .cli,
            error: result.primaryWarningErrorCode,
            environment: DiagnosticEnvironment.current(languagePreference: languagePreference),
            stage: stage
        )
        incident.reason = .operationFailed
        var steps: [String] = []
        if result.warnings.contains(where: { $0.hasPrefix("cache-reset:") }) {
            steps.append(localized(
                "Registration completed, but resetting the Quick Look cache did not finish cleanly. Try selecting the file in Finder and pressing Space, or test Quick Look now.",
                languagePreference: languagePreference
            ))
        }
        if result.warnings.contains("editor-preservation-unconfirmed") {
            steps.append(localized(
                "Default Markdown editor handlers could not be fully verified after registration. Check Open With in Finder if needed.",
                languagePreference: languagePreference
            ))
        }
        if result.warnings.contains("launchservices-spotlight-scan") {
            steps.append(localized(
                "LaunchServices reported a Spotlight scan warning during registration. Run `FluxMarkdown --quicklook-self-test` or test a Markdown file in Finder to verify Quick Look.",
                languagePreference: languagePreference
            ))
        }
        if steps.isEmpty {
            steps.append(localized(
                "Registration completed with a non-fatal system warning. Try selecting the file in Finder and pressing Space, or test Quick Look now.",
                languagePreference: languagePreference
            ))
        }
        let nextLabel = localized("Next step:", languagePreference: languagePreference)
        let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
        let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
        return """
        Stage: \(stage)
        \(nextLabel) \(steps.joined(separator: " "))
        \(reportLabel) \(incident.feedbackURL().absoluteString)
        \(summaryLabel)
        \(incident.report)

        """
    }

    private static func resolvedQuickLookCLIIncident(
        capturedIncident: ErrorIncident?,
        queryFailureStatus: Int32? = nil,
        stage: String,
        reason: IncidentReason,
        languagePreference: String?
    ) -> ErrorIncident {
        let env = DiagnosticEnvironment.current(languagePreference: languagePreference)
        if let capturedIncident {
            return capturedIncident.withCLIContext(environment: env, stage: stage, reason: reason)
        }
        let fallbackError: Error? = {
            guard let status = queryFailureStatus else { return nil }
            if status == -15 {
                return NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            }
            if status == -1 {
                return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
            }
            return NSError(domain: "QuickLookSelfTest", code: Int(status))
        }()
        var incident = ErrorIncident(
            kind: .quickLook,
            source: .cli,
            error: fallbackError,
            environment: env,
            stage: stage
        )
        incident.reason = reason
        return incident
    }

    /// Formats actionable next steps and a prefilled contextual feedback URL when CLI Quick Look self-test
    /// returns `quicklook_preview=unconfirmed` without misclassifying it as bundle corruption (H6-14, H9-44).
    static func formatQuickLookSelfTestUnconfirmed(
        capturedIncident: ErrorIncident? = nil,
        languagePreference: String? = nil
    ) -> String {
        let incident = resolvedQuickLookCLIIncident(
            capturedIncident: capturedIncident,
            stage: "self-test-unconfirmed",
            reason: .operationFailed,
            languagePreference: languagePreference
        )
        let nextStep = localized(
            "Quick Look did not confirm rendering the probe fixture (another preview extension may have handled it, or Finder's Quick Look cache needs refresh). Run `FluxMarkdown --quicklook-diagnostics` or `FluxMarkdown --repair-quicklook`, then select a Markdown file in Finder and press Space.",
            languagePreference: languagePreference
        )
        let nextLabel = localized("Next step:", languagePreference: languagePreference)
        let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
        let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
        return """
        Stage: self-test-unconfirmed
        \(nextLabel) \(nextStep)
        \(reportLabel) \(incident.feedbackURL().absoluteString)
        \(summaryLabel)
        \(incident.report)

        """
    }

    /// Formats actionable next steps when CLI Quick Look self-test could not query macOS logs (H9-42, H9-44, R45 Host F-14).
    static func formatQuickLookSelfTestEvidenceUnavailable(
        capturedIncident: ErrorIncident? = nil,
        queryFailureStatus: Int32? = nil,
        languagePreference: String? = nil
    ) -> String {
        let incident = resolvedQuickLookCLIIncident(
            capturedIncident: capturedIncident,
            queryFailureStatus: queryFailureStatus,
            stage: "self-test-log-unavailable",
            reason: .operationFailed,
            languagePreference: languagePreference
        )
        let nextStep = localized(
            "FluxMarkdown could not query macOS Quick Look logs to verify rendering. Test Quick Look manually by selecting a Markdown file in Finder and pressing Space.",
            languagePreference: languagePreference
        )
        let nextLabel = localized("Next step:", languagePreference: languagePreference)
        let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
        let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
        return """
        Stage: self-test-log-unavailable
        \(nextLabel) \(nextStep)
        \(reportLabel) \(incident.feedbackURL().absoluteString)
        \(summaryLabel)
        \(incident.report)

        """
    }

    /// Formats actionable next steps when CLI Quick Look self-test fails before previewing (H8-13, H9-44, R45 Host F-14).
    static func formatQuickLookSelfTestSetupFailed(
        capturedIncident: ErrorIncident? = nil,
        languagePreference: String? = nil
    ) -> String {
        let incident = resolvedQuickLookCLIIncident(
            capturedIncident: capturedIncident,
            stage: "self-test-setup",
            reason: .resourceUnavailable,
            languagePreference: languagePreference
        )
        let nextStep = localized(
            "The Quick Look self-test could not create its fixture or preview window. Verify the installed FluxMarkdown.app bundle is intact and retry `FluxMarkdown --quicklook-self-test`.",
            languagePreference: languagePreference
        )
        let nextLabel = localized("Next step:", languagePreference: languagePreference)
        let reportLabel = localized("Report this problem (review before publishing):", languagePreference: languagePreference)
        let summaryLabel = localized("Safe diagnostic summary (no document content or paths):", languagePreference: languagePreference)
        return """
        Stage: self-test-setup
        \(nextLabel) \(nextStep)
        \(reportLabel) \(incident.feedbackURL().absoluteString)
        \(summaryLabel)
        \(incident.report)

        """
    }

    /// Maps a full `QuickLookSelfTest.RunResult` to CLI stdout, stderr guidance, and exit code,
    /// preserving the captured incident identity and sanitized query error chain (R45 Host F-14).
    static func formatQuickLookSelfTestResult(
        result: QuickLookSelfTest.RunResult,
        languagePreference: String? = nil
    ) -> (stdout: String, stderr: String, exitCode: Int32) {
        switch result.outcome {
        case .passed:
            return ("quicklook_preview=rendered\n", "", 0)
        case .unconfirmed:
            return (
                "quicklook_preview=unconfirmed\n",
                formatQuickLookSelfTestUnconfirmed(
                    capturedIncident: result.capturedIncident,
                    languagePreference: languagePreference
                ),
                1
            )
        case .evidenceUnavailable:
            return (
                "quicklook_preview=evidence_unavailable\n",
                formatQuickLookSelfTestEvidenceUnavailable(
                    capturedIncident: result.capturedIncident,
                    queryFailureStatus: result.queryFailureStatus,
                    languagePreference: languagePreference
                ),
                1
            )
        case .setupFailed:
            return (
                "quicklook_preview=setup_failed\n",
                formatQuickLookSelfTestSetupFailed(
                    capturedIncident: result.capturedIncident,
                    languagePreference: languagePreference
                ),
                1
            )
        case .cancelled:
            let msg = localized("Quick Look self-test was cancelled before confirmation.", languagePreference: languagePreference) + "\n"
            return ("quicklook_preview=cancelled\n", msg, 1)
        case .alreadyRunning:
            let msg = localized("Quick Look self-test is already running.", languagePreference: languagePreference) + "\n"
            return ("quicklook_preview=already_running\n", msg, 1)
        }
    }

    /// Maps every `QuickLookSelfTest.Outcome` to distinct CLI machine-readable stdout, stderr guidance,
    /// and exit code so setup failures, log query failures, and cancellations never masquerade as `unconfirmed` (H8-13, H9-42, H9-44).
    static func formatQuickLookSelfTestResult(
        outcome: QuickLookSelfTest.Outcome,
        languagePreference: String? = nil
    ) -> (stdout: String, stderr: String, exitCode: Int32) {
        formatQuickLookSelfTestResult(
            result: QuickLookSelfTest.RunResult(outcome: outcome, queryFailureStatus: nil, capturedIncident: nil),
            languagePreference: languagePreference
        )
    }
}

/// Shared SIGPIPE-safe bounded terminal descriptor writer used by ALL CLI modes and `CLIExporter`
/// so a closed or backpressured output pipe never terminates the process with SIGPIPE, hangs exit,
/// or hides a mandatory machine acknowledgment failure (H22-24, H22-29).
enum CLITerminalIO {
    private static let installSigpipeOnce: Void = {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
    }()

    /// Injectable readiness/write hooks for deterministic tests covering a descriptor that
    /// reports writable then blocks in `write` (H23-11, H23-12).
    static var pollReadinessForTesting: ((Int32, Int32) -> Int32)?
    static var writeChunkForTesting: ((Int32, UnsafeRawPointer, Int) -> Int)?

    static func installPipePolicy() {
        _ = installSigpipeOnce
    }

    /// Writes `data` to `fd` bounded by an independent monotonic wall-clock deadline (`budgetSeconds`)
    /// without mutating the shared file description's `O_NONBLOCK` flags. Runs `poll(POLLOUT)` +
    /// atomic `PIPE_BUF` (512-byte) chunks on a supervised worker so even a blocking `Darwin.write`
    /// between `poll` and `write` (or on a stalled regular file) returns `false` within `budgetSeconds` (H23-11).
    @discardableResult
    static func writeBounded(
        _ data: Data,
        to fd: Int32,
        budgetSeconds: TimeInterval = 2.0,
        shouldCancelBeforeFirstByte: (() -> Bool)? = nil
    ) -> Bool {
        installPipePolicy()
        guard !data.isEmpty else { return true }
        if shouldCancelBeforeFirstByte?() == true { return false }
        let boundedBudget = max(0.02, budgetSeconds)
        let bytes = Array(data)
        let budgetNs = UInt64(boundedBudget * 1_000_000_000.0)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ budgetNs
        let maxChunk = 512 // POSIX PIPE_BUF atomic non-blocking chunk after POLLOUT
        let customPoll = pollReadinessForTesting
        let customWrite = writeChunkForTesting

        let stateLock = NSLock()
        var timedOut = false
        var succeeded = false
        let done = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInitiated).async {
            var offset = 0
            var completedOK = true
            while offset < bytes.count {
                stateLock.lock()
                let abandoned = timedOut
                stateLock.unlock()
                if abandoned || (offset == 0 && shouldCancelBeforeFirstByte?() == true) {
                    completedOK = false
                    break
                }
                let now = DispatchTime.now().uptimeNanoseconds
                if now >= deadlineNs {
                    completedOK = false
                    break
                }
                let remainingMs = Int32(min(Int64(Int32.max), max(1, Int64((deadlineNs - now) / 1_000_000))))
                let pollSliceMs = (offset == 0 && shouldCancelBeforeFirstByte != nil) ? min(remainingMs, 25) : remainingMs
                if let customPoll {
                    let revents = customPoll(fd, pollSliceMs)
                    if revents == 0 && pollSliceMs < remainingMs {
                        continue
                    }
                    if revents <= 0 || (revents & Int32(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        completedOK = false
                        break
                    }
                    guard (revents & Int32(POLLOUT)) != 0 else { continue }
                } else {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let pr = Darwin.poll(&pfd, 1, pollSliceMs)
                    if pr == 0 {
                        if pollSliceMs < remainingMs { continue }
                        completedOK = false
                        break
                    }
                    if pr < 0 {
                        if errno == EINTR { continue }
                        completedOK = false
                        break
                    }
                    if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        completedOK = false
                        break
                    }
                    guard (pfd.revents & Int16(POLLOUT)) != 0 else {
                        continue
                    }
                }
                stateLock.lock()
                let abandonedBeforeWrite = timedOut
                stateLock.unlock()
                if abandonedBeforeWrite || (offset == 0 && shouldCancelBeforeFirstByte?() == true) {
                    completedOK = false
                    break
                }
                let chunkLen = min(maxChunk, bytes.count - offset)
                let written = bytes.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    let ptr = base.advanced(by: offset)
                    if let customWrite {
                        return customWrite(fd, ptr, chunkLen)
                    }
                    return Darwin.write(fd, ptr, chunkLen)
                }
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    completedOK = false
                    break
                }
            }
            stateLock.lock()
            if !timedOut {
                succeeded = completedOK && (offset == bytes.count)
            }
            stateLock.unlock()
            done.signal()
        }

        let waitResult = done.wait(timeout: .now() + boundedBudget)
        stateLock.lock()
        if waitResult == .timedOut {
            timedOut = true
            succeeded = false
        }
        let result = succeeded
        stateLock.unlock()
        return result
    }

    /// Services stdout and stderr independently under one shared wall-clock budget so a full
    /// stdout pipe never blocks stderr delivery or vice versa. Every requested non-empty stream
    /// starts marked unsuccessful (`false`) until its write actually finishes (H22-24, H23-12).
    @discardableResult
    static func writeOutputs(
        stdout stdoutData: Data?,
        stderr stderrData: Data?,
        stdoutFD: Int32 = STDOUT_FILENO,
        stderrFD: Int32 = STDERR_FILENO,
        budgetSeconds: TimeInterval = 2.0
    ) -> (stdoutOK: Bool, stderrOK: Bool) {
        installPipePolicy()
        let needsStdout = (stdoutData != nil && !(stdoutData!.isEmpty))
        let needsStderr = (stderrData != nil && !(stderrData!.isEmpty))
        let lock = NSLock()
        var outOK = !needsStdout
        var errOK = !needsStderr
        let group = DispatchGroup()
        if let stdoutData, !stdoutData.isEmpty {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = writeBounded(stdoutData, to: stdoutFD, budgetSeconds: budgetSeconds)
                lock.lock(); outOK = ok; lock.unlock()
                group.leave()
            }
        }
        if let stderrData, !stderrData.isEmpty {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = writeBounded(stderrData, to: stderrFD, budgetSeconds: budgetSeconds)
                lock.lock(); errOK = ok; lock.unlock()
                group.leave()
            }
        }
        let waitResult = group.wait(timeout: .now() + max(0.05, budgetSeconds) + 0.25)
        lock.lock()
        let res = (
            stdoutOK: waitResult == .timedOut ? (needsStdout ? outOK : true) : outOK,
            stderrOK: waitResult == .timedOut ? (needsStderr ? errOK : true) : errOK
        )
        lock.unlock()
        return res
    }

    /// Delivers mandatory machine-readable stdout and optional stderr for CLI commands such as
    /// `--repair-quicklook` and `--quicklook-self-test`. When mandatory stdout delivery fails
    /// after an otherwise successful operation, emits a brief bounded stderr notice if possible
    /// and returns a nonzero delivery failure exit code without repeating the operation (H23-12).
    @discardableResult
    static func deliverMandatoryStdoutResult(
        operationExitCode: Int32,
        stdout: Data,
        stderr: Data?,
        stdoutDeliveryFailureNotice: String,
        stdoutFD: Int32 = STDOUT_FILENO,
        stderrFD: Int32 = STDERR_FILENO,
        budgetSeconds: TimeInterval = 2.0
    ) -> Int32 {
        let io = writeOutputs(
            stdout: stdout,
            stderr: stderr,
            stdoutFD: stdoutFD,
            stderrFD: stderrFD,
            budgetSeconds: budgetSeconds
        )
        guard io.stdoutOK else {
            if io.stderrOK, !stdoutDeliveryFailureNotice.isEmpty {
                let notice = stdoutDeliveryFailureNotice.hasSuffix("\n")
                    ? stdoutDeliveryFailureNotice
                    : (stdoutDeliveryFailureNotice + "\n")
                _ = writeBounded(Data(notice.utf8), to: stderrFD, budgetSeconds: min(0.5, max(0.05, budgetSeconds)))
            }
            return operationExitCode != 0 ? operationExitCode : 1
        }
        return operationExitCode
    }

    /// Emits the mandatory `--register-only` acknowledgment token and returns whether delivery succeeded (H22-24).
    @discardableResult
    static func emitRegisterOnlyAcknowledgment(
        token: String,
        to fd: Int32 = STDOUT_FILENO,
        budgetSeconds: TimeInterval = 2.0
    ) -> Bool {
        writeBounded(Data("flux_register_only_ack=\(token)\n".utf8), to: fd, budgetSeconds: budgetSeconds)
    }

    /// Delivers the JSON payload for `--default-md-state` with localized stderr guidance if
    /// stdout cannot be written (H32-10).
    @discardableResult
    static func deliverDefaultMDStateResult(
        state: [String: String],
        languagePreference: String?,
        stdoutFD: Int32 = STDOUT_FILENO,
        stderrFD: Int32 = STDERR_FILENO,
        budgetSeconds: TimeInterval = 2.0
    ) throws -> Int32 {
        let data = try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
        return deliverMandatoryStdoutResult(
            operationExitCode: 0,
            stdout: data,
            stderr: nil,
            stdoutDeliveryFailureNotice: CLIErrorGuidance.localized(
                "Default Markdown editor state could not be written to stdout. Redirect output to a writable destination and try again.",
                languagePreference: languagePreference
            ),
            stdoutFD: stdoutFD,
            stderrFD: stderrFD,
            budgetSeconds: budgetSeconds
        )
    }

    /// Delivers the role-aware JSON payload for `--default-md-roles` with localized stderr guidance
    /// if stdout cannot be written (R40 build_scripts_tests F-02).
    @discardableResult
    static func deliverDefaultMDRolesResult(
        roles: [String: [String: String]],
        languagePreference: String?,
        stdoutFD: Int32 = STDOUT_FILENO,
        stderrFD: Int32 = STDERR_FILENO,
        budgetSeconds: TimeInterval = 2.0
    ) throws -> Int32 {
        let payload: [String: Any] = [
            "format": "role-handlers",
            "schemaVersion": 1,
            "roles": roles,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return deliverMandatoryStdoutResult(
            operationExitCode: 0,
            stdout: data,
            stderr: nil,
            stdoutDeliveryFailureNotice: CLIErrorGuidance.localized(
                "Default Markdown editor state could not be written to stdout. Redirect output to a writable destination and try again.",
                languagePreference: languagePreference
            ),
            stdoutFD: stdoutFD,
            stderrFD: stderrFD,
            budgetSeconds: budgetSeconds
        )
    }

    /// Delivers the text summary for `--quicklook-diagnostics` with localized stderr guidance if
    /// stdout cannot be written (H32-10).
    @discardableResult
    static func deliverQuickLookDiagnosticsResult(
        summary: String,
        languagePreference: String?,
        stdoutFD: Int32 = STDOUT_FILENO,
        stderrFD: Int32 = STDERR_FILENO,
        budgetSeconds: TimeInterval = 2.0
    ) -> Int32 {
        let payload = summary.hasSuffix("\n") ? summary : (summary + "\n")
        return deliverMandatoryStdoutResult(
            operationExitCode: 0,
            stdout: Data(payload.utf8),
            stderr: nil,
            stdoutDeliveryFailureNotice: CLIErrorGuidance.localized(
                "Quick Look diagnostics could not be written to stdout. Redirect output to a writable destination and try again.",
                languagePreference: languagePreference
            ),
            stdoutFD: stdoutFD,
            stderrFD: stderrFD,
            budgetSeconds: budgetSeconds
        )
    }
}
