import AppKit
import WebKit
import os.log

final class CLIAppDelegate: NSObject, NSApplicationDelegate {
    private var exporter: CLIExporter?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--export-pdf"), idx + 1 < args.count else {
            fputs("Usage: FluxMarkdown --export-pdf <input.md> [output.pdf]\n", stderr)
            CLIErrorGuidance.printReport(); exit(1)
        }

        let inputPath  = args[idx + 1]
        let outputPath = args.count > idx + 2 ? args[idx + 2] : nil
        let inputURL   = URL(fileURLWithPath: inputPath).standardizedFileURL

        guard FileManager.default.fileExists(atPath: inputURL.path) else {
            fputs("Error: file not found: \(inputURL.path)\n", stderr)
            CLIErrorGuidance.printReport(); exit(1)
        }

        let outputURL: URL
        if let op = outputPath {
            outputURL = URL(fileURLWithPath: op).standardizedFileURL
        } else {
            outputURL = inputURL.deletingPathExtension().appendingPathExtension("pdf")
        }

        exporter = CLIExporter(input: inputURL, output: outputURL)
        exporter?.run()
    }
}

final class CLIExporter: NSObject {

    private let inputURL:  URL
    private let outputURL: URL
    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "CLIExporter")

    private var webView: WKWebView!
    private var offscreenWindow: NSWindow!
    private var rendererReady = false
    private var deadline: DispatchWorkItem?
    private var rendererBundleSchemeHandler: RendererBundleSchemeHandler?
    private var loadedContent = ""
    private var loadedTruncated = false

    init(input: URL, output: URL) {
        self.inputURL  = input
        self.outputURL = output
    }

    func run() {
        let timeout = DispatchWorkItem { fputs("Error: PDF export timed out\n", stderr); CLIErrorGuidance.printReport(); exit(1) }
        deadline = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: timeout)
        readInputOnce()
        setupWebView()
        loadRenderer()
    }

    private func readInputOnce() {
        do {
            if inputURL.pathExtension.lowercased() == "tsv" {
                let preview = try PreviewFileReader.read(inputURL)
                loadedContent = preview.content
                loadedTruncated = preview.isTruncated
            } else {
                let data = try BoundedFileReader.read(inputURL, maxBytes: BoundedFileReader.documentLimit)
                guard let text = String(data: data, encoding: .utf8) else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                loadedContent = PreviewFileReader.wrapMermaidIfNeeded(text, for: inputURL)
                loadedTruncated = false
            }
        } catch {
            fputs("Error: cannot read input\n", stderr)
            CLIErrorGuidance.printReport(); exit(1)
        }
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        let ucc    = WKUserContentController()
        ucc.add(self, name: "logger")

        let debugScript = WKUserScript(source: """
            window.onerror = function(msg, url, line) {
                window.webkit.messageHandlers.logger.postMessage("JS Error: " + msg + " at " + line);
            };
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        ucc.addUserScript(debugScript)

        config.userContentController = ucc

        let handler = LocalSchemeHandler()
        handler.baseDirectory = inputURL.deletingLastPathComponent()
        if inputURL.pathExtension.lowercased() != "tsv" {
            handler.allowedFileURLs = MarkdownImageDataCollector.referencedLocalImageURLs(
                from: inputURL,
                content: loadedContent
            )
        }
        config.setURLSchemeHandler(handler, forURLScheme: "local-md")

        if let rendererHandler = RendererBundleSchemeHandler(bundle: .main) {
            config.setURLSchemeHandler(rendererHandler, forURLScheme: RendererBundleSchemeHandler.scheme)
            rendererBundleSchemeHandler = rendererHandler
        }

        let renderWidth: CGFloat  = 595.28
        let renderHeight: CGFloat = 1200

        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: renderWidth, height: renderHeight),
                            configuration: config)
        webView.appearance = NSAppearance(named: .aqua)
        webView.navigationDelegate = self

        offscreenWindow = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: renderWidth, height: renderHeight),
            styleMask:   [.borderless],
            backing:     .buffered,
            defer:       false
        )
        offscreenWindow.isOpaque = false
        offscreenWindow.contentView = webView
        offscreenWindow.orderBack(nil)
    }

    private func loadRenderer() {
        guard rendererBundleSchemeHandler != nil else {
            fputs("Error: index.html not found in bundle\n", stderr)
            CLIErrorGuidance.printReport(); exit(1)
        }
        let url = RendererBundleSchemeHandler.rendererURL()
        fputs("Loading renderer from: \(url.absoluteString)\n", stderr)
        webView.load(URLRequest(url: url))
    }

    private func renderAndExport() {
        let content = loadedContent
        guard let contentData = try? JSONSerialization.data(withJSONObject: [content]),
              let jsonArray   = String(data: contentData, encoding: .utf8) else {
            fputs("Error: cannot encode content\n", stderr)
            CLIErrorGuidance.printReport(); exit(1)
        }
        let safeArg = String(jsonArray.dropFirst().dropLast())

        let pref = AppearancePreference.shared
        let fontSize = pref.baseFontSize
        var options: [String: Any] = [
            "context":            "app",
            "baseUrl":            inputURL.deletingLastPathComponent().path,
            "theme":              "light",
            "fontSize":           fontSize,
            "codeHighlightTheme": pref.codeHighlightTheme,
            "enableMermaid":      pref.enableMermaid,
            "enableKatex":        pref.enableKatex,
            "enableEmoji":        pref.enableEmoji,
            "enableTypst":        pref.enableTypst,
            "uiLanguage":         pref.uiLanguage,
        ]
        if inputURL.pathExtension.lowercased() == "tsv" {
            options["format"] = "tsv"
            options["isTruncated"] = loadedTruncated
        } else {
            options["imageData"] = MarkdownImageDataCollector.collectImageData(
                from: inputURL, content: content, fileExtensions: ["svg"])
        }
        guard let optData = try? JSONSerialization.data(withJSONObject: options),
              let optJson  = String(data: optData, encoding: .utf8) else {
            fputs("Error: cannot encode options\n", stderr)
            CLIErrorGuidance.printReport(); exit(1)
        }

        let js = "await window.renderMarkdown(\(safeArg), \(optJson));\n" + RendererExportPreparation.pdfScript
        webView.callAsyncJavaScript(js, arguments: ["fontSize": fontSize], in: nil, in: .page) { [weak self] result in
            switch result {
            case .failure(let error):
                fputs("Error: export rendering failed: \(error.localizedDescription)\n", stderr)
                CLIErrorGuidance.printReport(); exit(1)
            case .success(let value):
                switch RendererExportPreparation.decode(value) {
                case .ready:
                    fputs("Capturing PDF via NSPrintOperation…\n", stderr)
                    DispatchQueue.main.async {
                        self?.runPrintOperation()
                    }
                case .mathematics:
                    fputs("Error: export blocked by mathematics rendering error in document\n", stderr)
                    CLIErrorGuidance.printReport(); exit(1)
                case .none:
                    fputs("Error: unexpected export readiness response\n", stderr)
                    CLIErrorGuidance.printReport(); exit(1)
                }
            }
        }
    }

    private func runPrintOperation() {
        dispatchPrecondition(condition: .onQueue(.main))
        let a4PaperSize = NSSize(width: 595.0, height: 842.0)
        let printInfo = NSPrintInfo()
        printInfo.paperSize = a4PaperSize
        printInfo.horizontalPagination = .fit
        printInfo.verticalPagination = .automatic
        printInfo.topMargin    = 0
        printInfo.bottomMargin = 0
        printInfo.leftMargin   = 0
        printInfo.rightMargin  = 0
        printInfo.isHorizontallyCentered = false
        printInfo.isVerticallyCentered   = false
        printInfo.jobDisposition = .save
        printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = outputURL

        offscreenWindow.setContentSize(a4PaperSize)
        webView.frame = NSRect(origin: .zero, size: a4PaperSize)

        let printOperation = webView.printOperation(with: printInfo)
        printOperation.showsPrintPanel    = false
        printOperation.showsProgressPanel = false
        printOperation.view?.frame = NSRect(origin: .zero, size: a4PaperSize)

        // NSPrintOperation is an AppKit UI object and must execute on the main thread.
        let success = printOperation.run()
        if success && FileManager.default.fileExists(atPath: outputURL.path) {
            fputs("✅ PDF exported to: \(outputURL.path)\n", stdout)
            exit(0)
        } else {
            fputs("Error: PDF file not created at \(outputURL.path)\n", stderr)
            CLIErrorGuidance.printReport(); exit(1)
        }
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
        defer { CLIErrorGuidance.printReport(); exit(1) }
        fputs("CLIExporter: webView didFail: \(error.localizedDescription)\n", stderr)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation nav: WKNavigation!, withError error: Error) {
        defer { CLIErrorGuidance.printReport(); exit(1) }
        fputs("CLIExporter: didFailProvisional: \(error.localizedDescription)\n", stderr)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fputs("CLIExporter: WebContent process terminated unexpectedly\n", stderr)
        CLIErrorGuidance.printReport(); exit(1)
    }
}

extension CLIExporter: WKScriptMessageHandler {
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard RendererBridgePolicy.accepts(message) else { return }
        guard message.name == "logger", let body = message.body as? String else { return }
        os_log("CLIExporter JS: %{public}@", log: logger, type: .debug, body)

        if body == "rendererReady" && !rendererReady {
            rendererReady = true
            renderAndExport()
        }
    }
}

private enum CLIErrorGuidance {
    static func printReport() {
        let incident = ErrorIncident(kind: .exportPDF, source: .cli, environment: DiagnosticEnvironment.current())
        fputs("Try a readable UTF-8 Markdown file and a writable output folder.\n", stderr)
        fputs("Report this problem (review before publishing): \(incident.feedbackURL().absoluteString)\n", stderr)
        fputs("Safe diagnostic summary (no document content or paths):\n\(incident.report)\n", stderr)
    }
}
