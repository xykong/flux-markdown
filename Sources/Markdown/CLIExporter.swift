import AppKit
import Darwin
import WebKit
import os.log

enum CLIPathValidationError: Error, Equatable {
    case emptyPath
    case outputEqualsInput
    case outputIsDirectory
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
        guard let parsed = CLIExporter.parseArguments(args) else {
            fputs("Usage: FluxMarkdown --export-pdf <input.md> [output.pdf]\n", stderr)
            CLIErrorGuidance.printReport(kind: .exportPDF, stage: .validateArguments)
            exit(1)
        }

        exporter = CLIExporter(rawInputURL: parsed.rawInputURL, outputURL: parsed.outputURL)
        exporter?.run()
    }
}

final class CLIExporter: NSObject {
    static let defaultTimeoutSeconds: TimeInterval = 60

    static func parseArguments(_ args: [String]) -> (rawInputURL: URL, outputURL: URL)? {
        guard case .exportPDF(let inputPath, let outputPath) = CLIArgumentRouter.parse(args) else {
            return nil
        }
        let rawInputURL = URL(fileURLWithPath: inputPath, isDirectory: false)
        let outputURL = outputPath.map { URL(fileURLWithPath: $0, isDirectory: false).standardizedFileURL }
            ?? rawInputURL.standardizedFileURL.deletingPathExtension().appendingPathExtension("pdf")
        return (rawInputURL, outputURL)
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

    private let rawInputURL: URL
    private let outputURL: URL
    private let timeoutSeconds: TimeInterval
    private let exitHandler: (Int32) -> Void
    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "CLIExporter")

    private var resolvedInputURL: URL?
    private var inputIdentity: FileIdentity?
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
    private var activePrintArbiter: PDFPublicationArbiter?
    private var cancelActivePrint: (() -> Void)?
    /// Test hook invoked inside async `run()` before input/output path resolution so timeout can be tested deterministically.
    var beforePathResolutionHook: (() -> Void)?

    convenience init(input: URL, output: URL) {
        self.init(rawInputURL: input, outputURL: output)
    }

    init(
        rawInputURL: URL,
        outputURL: URL,
        timeoutSeconds: TimeInterval = CLIExporter.defaultTimeoutSeconds,
        exitHandler: @escaping (Int32) -> Void = { exit($0) }
    ) {
        self.rawInputURL = rawInputURL
        self.outputURL = outputURL
        self.timeoutSeconds = timeoutSeconds
        self.exitHandler = exitHandler
    }

    private func isFinished() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return finished
    }

    private func finishOnce(
        exitCode: Int32,
        message: String? = nil,
        toStdout: Bool = false,
        reportKind: FailureKind? = nil,
        stage: CLIExportStage? = nil,
        error: Error? = nil,
        reason: IncidentReason? = nil,
        renderingBlocker: FailureKind? = nil,
        fromTimeout: Bool = false
    ) {
        stateLock.lock()
        guard !finished else {
            stateLock.unlock()
            return
        }
        // Arbitrate timeout vs destination commit through the ONE shared PDFPublicationArbiter (H14):
        // if commit has already claimed ownership, timeout MUST yield so staging cleanup & real result finish.
        if fromTimeout, let arbiter = activePrintArbiter {
            guard arbiter.tryCancelBeforeCommit() else {
                stateLock.unlock()
                return
            }
        }
        finished = true
        let timer = deadlineTimer
        deadlineTimer = nil
        let cancelPrint = cancelActivePrint
        cancelActivePrint = nil
        activePrintArbiter = nil
        stateLock.unlock()

        timer?.cancel()
        if exitCode != 0 {
            // Finishes synchronous staging cleanup BEFORE invoking exitHandler (H14).
            cancelPrint?()
        }
        if let message {
            fputs(message, toStdout ? stdout : stderr)
        }
        if exitCode != 0, let reportKind, let stage {
            CLIErrorGuidance.printReport(
                kind: reportKind,
                stage: stage,
                error: error,
                reason: reason,
                renderingBlocker: renderingBlocker
            )
        }
        exitHandler(exitCode)
    }

    func armWallClockDeadline() {
        stateLock.lock()
        guard !finished, deadlineTimer == nil else {
            stateLock.unlock()
            return
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler { [weak self] in
            self?.finishOnce(
                exitCode: 1,
                message: "Error: PDF export timed out\n",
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

        let rawInput = rawInputURL
        let output = outputURL
        let pathHook = beforePathResolutionHook
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            pathHook?()
            guard let self, !self.isFinished() else { return }

            if let validationError = Self.validateOutputDestination(
                rawInputURL: rawInput,
                resolvedInputURL: nil,
                outputURL: output
            ) {
                self.handleValidationFailure(validationError)
                return
            }

            let resolved: URL
            switch DocumentOpenSupport.resolveForOpening(rawInput) {
            case .success(let url):
                resolved = url
            case .failure(let error):
                let kind = DocumentOpenSupport.failureKind(for: error)
                let reason = DocumentOpenSupport.failureReason(for: error, url: rawInput)
                self.finishOnce(
                    exitCode: 1,
                    message: "Error: cannot open input (\(kind.rawValue))\n",
                    reportKind: kind,
                    stage: .resolveInput,
                    error: error,
                    reason: reason
                )
                return
            }

            if let validationError = Self.validateOutputDestination(
                rawInputURL: rawInput,
                resolvedInputURL: resolved,
                outputURL: output
            ) {
                self.handleValidationFailure(validationError)
                return
            }

            let content: String
            let truncated: Bool
            let identity: FileIdentity?
            do {
                let rev = BoundedFileReader.revision(at: resolved)
                identity = rev?.identity
                if resolved.pathExtension.lowercased() == "tsv" {
                    let preview = try PreviewFileReader.read(resolved)
                    content = preview.content
                    truncated = preview.isTruncated
                } else {
                    let data = try BoundedFileReader.read(resolved, maxBytes: BoundedFileReader.documentLimit)
                    let text = try DocumentTextDecoder.decode(data).text
                    content = PreviewFileReader.wrapMermaidIfNeeded(text, for: resolved)
                    truncated = false
                }
            } catch {
                let kind = DocumentOpenSupport.failureKind(for: error)
                let reason = DocumentOpenSupport.failureReason(for: error, url: resolved)
                self.finishOnce(
                    exitCode: 1,
                    message: "Error: cannot read input (\(kind.rawValue))\n",
                    reportKind: kind,
                    stage: .readInput,
                    error: error,
                    reason: reason
                )
                return
            }

            if self.isFinished() { return }

            let analysis: MarkdownImageDataCollector.AnalysisResult?
            if resolved.pathExtension.lowercased() == "tsv" {
                analysis = nil
            } else {
                analysis = MarkdownImageDataCollector.analyze(
                    from: resolved,
                    content: content,
                    limits: .hostApp,
                    inlineFileExtensions: ["svg"],
                    includeInlinePayload: true,
                    absoluteImageFolders: [resolved.deletingLastPathComponent()],
                    shouldCancel: { [weak self] in self?.isFinished() ?? true }
                )
            }

            if self.isFinished() { return }

            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isFinished() else { return }
                self.resolvedInputURL = resolved
                self.inputIdentity = identity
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
                message: "Error: output path must not overwrite the input file\n",
                reportKind: .exportPDF,
                stage: .validateArguments
            )
        case .outputIsDirectory:
            finishOnce(
                exitCode: 1,
                message: "Error: output path is a directory\n",
                reportKind: .exportPDF,
                stage: .validateArguments
            )
        case .emptyPath:
            finishOnce(
                exitCode: 1,
                message: "Error: output path is empty\n",
                reportKind: .exportPDF,
                stage: .validateArguments
            )
        }
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.add(self, name: "logger")
        config.userContentController = ucc

        let handler = LocalSchemeHandler()
        handler.limits = .hostApp
        if let analysis = imageAnalysis {
            handler.setAuthorizedResources(
                analysis.authorizedResources,
                baseDirectory: analysis.canonicalBaseDirectory,
                prefixAliases: analysis.prefixAliases
            )
        } else if let inputURL = resolvedInputURL {
            handler.setAuthorizedResources([], baseDirectory: inputURL.deletingLastPathComponent())
        }
        localSchemeHandler = handler
        config.setURLSchemeHandler(handler, forURLScheme: "local-md")

        if let rendererHandler = RendererBundleSchemeHandler(bundle: .main) {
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

    private func loadRenderer() {
        guard rendererBundleSchemeHandler != nil, let webView else {
            finishOnce(
                exitCode: 1,
                message: "Error: index.html not found in bundle\n",
                reportKind: .rendererResources,
                stage: .loadRenderer
            )
            return
        }
        let url = RendererBundleSchemeHandler.rendererURL()
        fputs("Loading renderer from: \(url.absoluteString)\n", stderr)
        webView.load(URLRequest(url: url))
    }

    private func renderAndExport() {
        guard let inputURL = resolvedInputURL, let webView else { return }
        let content = loadedContent
        guard let contentData = try? JSONSerialization.data(withJSONObject: [content]),
              let jsonArray = String(data: contentData, encoding: .utf8) else {
            finishOnce(
                exitCode: 1,
                message: "Error: cannot encode content\n",
                reportKind: .renderer,
                stage: .renderDocument
            )
            return
        }
        let safeArg = String(jsonArray.dropFirst().dropLast())

        let pref = AppearancePreference.shared
        let fontSize = pref.baseFontSize
        var options: [String: Any] = [
            "context": "app",
            "baseUrl": inputURL.deletingLastPathComponent().path,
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
                message: "Error: cannot encode options\n",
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
                    message: "Error: export rendering failed\n",
                    reportKind: .renderer,
                    stage: .renderDocument,
                    error: error
                )
            case .success(let value):
                switch RendererExportPreparation.decode(value) {
                case .ready:
                    fputs("Capturing PDF via NSPrintOperation…\n", stderr)
                    DispatchQueue.main.async {
                        self.runPrintOperation()
                    }
                case .mathematics:
                    self.finishOnce(
                        exitCode: 1,
                        message: "Error: export blocked by mathematics rendering error in document\n",
                        reportKind: .exportPDF,
                        stage: .prepareExport,
                        renderingBlocker: .math
                    )
                case .diagram(let engine):
                    self.finishOnce(
                        exitCode: 1,
                        message: "Error: export blocked by diagram rendering error in document\n",
                        reportKind: .exportPDF,
                        stage: .prepareExport,
                        renderingBlocker: DiagramBlockerEngine.failureKind(for: engine)
                    )
                case .image:
                    self.finishOnce(
                        exitCode: 1,
                        message: "Error: export blocked by an image that could not be loaded\n",
                        reportKind: .exportPDF,
                        stage: .prepareExport,
                        renderingBlocker: .images
                    )
                case .timeout:
                    self.finishOnce(
                        exitCode: 1,
                        message: "Error: export preparation timed out\n",
                        reportKind: .exportPDF,
                        stage: .timeout,
                        renderingBlocker: .renderer
                    )
                case .renderFailed:
                    self.finishOnce(
                        exitCode: 1,
                        message: "Error: document failed to render cleanly and cannot be exported\n",
                        reportKind: .renderer,
                        stage: .renderDocument
                    )
                case .readyPackage, .none:
                    self.finishOnce(
                        exitCode: 1,
                        message: "Error: unexpected export readiness response\n",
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
        _ = WebRendererHost.exportPDF(
            from: webView,
            in: offscreenWindow,
            to: capturedOutputURL,
            paperSize: a4PaperSize,
            protectedInputURLs: protectedURLs,
            protectedInputIdentity: inputIdentity,
            arbiter: sharedArbiter,
            onRunnerCreated: { [weak self] cancelPrint in
                guard let self else {
                    cancelPrint()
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
                    cancelPrint()
                }
            }
        ) { [weak self] success in
            guard let self else { return }
            if success {
                self.finishOnce(
                    exitCode: 0,
                    message: "✅ PDF exported to: \(capturedOutputURL.path)\n",
                    toStdout: true
                )
            } else {
                self.finishOnce(
                    exitCode: 1,
                    message: "Error: PDF file not created at \(capturedOutputURL.path)\n",
                    reportKind: .exportPDF,
                    stage: .printPDF
                )
            }
        }
    }

    /// Exposed internally for testing unified timeout/commit arbitration with a custom staging cleanup hook (H14).
    func attachPrintArbiterForTesting(_ arbiter: PDFPublicationArbiter, cancelCleanup: @escaping () -> Void) {
        stateLock.lock()
        activePrintArbiter = arbiter
        cancelActivePrint = cancelCleanup
        stateLock.unlock()
    }

    func triggerTimeoutForTesting() {
        finishOnce(
            exitCode: 1,
            message: "Error: PDF export timed out\n",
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
        fputs("CLIExporter: webView didFinish navigation\n", stderr)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        os_log("CLIExporter navigation failed (domain=%{public}@ code=%ld)", log: logger, type: .error, nsError.domain, nsError.code)
        finishOnce(
            exitCode: 1,
            message: "CLIExporter: renderer navigation failed\n",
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
            message: "CLIExporter: renderer provisional navigation failed\n",
            reportKind: .renderer,
            stage: .loadRenderer,
            error: error
        )
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishOnce(
            exitCode: 1,
            message: "CLIExporter: WebContent process terminated unexpectedly\n",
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
    static func guidanceLine(kind: FailureKind, stage: CLIExportStage, renderingBlocker: FailureKind? = nil) -> String {
        if renderingBlocker == .math {
            return "Fix the mathematics syntax error in the Markdown source before exporting to PDF."
        }
        switch stage {
        case .validateArguments:
            return "Pass a readable Markdown/TSV input file and a distinct non-directory output PDF path."
        case .resolveInput, .readInput:
            return "Check that the input file exists, is readable UTF-8/supported text within the 32 MiB limit, and you have permission to read it."
        case .loadRenderer:
            return "Reinstall FluxMarkdown from https://github.com/xykong/flux-markdown/releases/latest so bundled renderer assets are intact."
        case .renderDocument:
            return "Verify the document opens in FluxMarkdown without top-level rendering errors, then retry export."
        case .prepareExport:
            return "Verify all local images, diagrams, and formulas render cleanly before exporting."
        case .timeout:
            return "The export exceeded the timeout. Check slow network/external volumes or simplify large diagrams, then retry."
        case .printPDF:
            return "Verify the destination folder exists and is writable, and does not match the input file."
        }
    }

    static func summary(
        kind: FailureKind,
        stage: CLIExportStage,
        error: Error? = nil,
        reason: IncidentReason? = nil,
        renderingBlocker: FailureKind? = nil
    ) -> String {
        var incident = ErrorIncident(
            kind: kind,
            source: .cli,
            error: error,
            environment: DiagnosticEnvironment.current(),
            stage: stage.incidentStage
        )
        if let reason {
            incident.reason = reason
        }
        if let renderingBlocker, (kind == .exportPDF || kind == .exportHTML) {
            incident.renderingBlocker = renderingBlocker
        }
        let nextStep = guidanceLine(kind: kind, stage: stage, renderingBlocker: renderingBlocker)
        return """
        Stage: \(stage.rawValue)
        Next step: \(nextStep)
        Report this problem (review before publishing): \(incident.feedbackURL().absoluteString)
        Safe diagnostic summary (no document content or paths):
        \(incident.report)
        """
    }

    static func printReport(
        kind: FailureKind = .exportPDF,
        stage: CLIExportStage = .printPDF,
        error: Error? = nil,
        reason: IncidentReason? = nil,
        renderingBlocker: FailureKind? = nil
    ) {
        fputs(summary(kind: kind, stage: stage, error: error, reason: reason, renderingBlocker: renderingBlocker) + "\n", stderr)
    }

    /// Formats stderr output for an invalid CLI invocation, attaching the safe validation summary
    /// and prefilled feedback URL whenever a recognized export mode (`--export-pdf`) failed parsing (H22).
    static func formatInvalidInvocation(message: String, mode: String?) -> String {
        var lines = ["Error: \(message)"]
        if mode == "--export-pdf" {
            lines.append(summary(kind: .exportPDF, stage: .validateArguments, reason: .invalidInput))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
