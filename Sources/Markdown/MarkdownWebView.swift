import SwiftUI
import AppKit
import WebKit
import os.log
import CoreGraphics

enum ViewMode {
    case preview
    case source
}

struct MarkdownWebView: NSViewRepresentable {
    var content: String
    var isTruncated: Bool = false
    var fileURL: URL?
    var appearanceMode: AppearanceMode = .light
    var viewMode: ViewMode = .preview
    var baseFontSize: Double = 14
    var enableMermaid: Bool = true
    var enableKatex: Bool = true
    var enableEmoji: Bool = true
    var enableTypst: Bool = true
    var codeHighlightTheme: String = "default"
    var collapseBlockquotesByDefault: Bool = false
    var showLineNumbers: Bool = true
    var showCopyButtons: Bool = true
    var defaultCopyFormat: DefaultCopyFormat = .richText
    var contentsSide: ContentsSidebarSide = .right
    var starReminder: StarReminderSession? = nil
    
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.teardown(webView: webView)
    }

    func makeNSView(context: Context) -> WKWebView {
        let coordinator = context.coordinator

        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.processPool = WebRendererHost.sharedProcessPool
        webConfiguration.websiteDataStore = .default()
        let userContentController = WKUserContentController()
        WebRendererHost.registerMessageHandlers(coordinator, on: userContentController, names: WebRendererHost.appMessageHandlers)
        
        let debugSource = """
        window.onerror = function(msg, url, line, col, error) {
            window.webkit.messageHandlers.logger.postMessage("JS Error: " + msg + " at " + line + ":" + col);
        };
        var originalLog = console.log;
        console.log = function(msg) {
            window.webkit.messageHandlers.logger.postMessage("JS Log: " + msg);
            if (originalLog) originalLog(msg);
        };
        console.error = function(msg) {
            window.webkit.messageHandlers.logger.postMessage("JS Error Log: " + msg);
        };
        window.addEventListener('load', function() {
             window.webkit.messageHandlers.logger.postMessage("Window Loaded");
        });
        """
        let userScript = WKUserScript(source: debugSource, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        userContentController.addUserScript(userScript)
        
        webConfiguration.userContentController = userContentController

        let localSchemeHandler = LocalSchemeHandler()
        localSchemeHandler.limits = .hostApp
        webConfiguration.setURLSchemeHandler(localSchemeHandler, forURLScheme: "local-md")

        if let rendererHandler = RendererBundleSchemeHandler(bundle: .main) {
            webConfiguration.setURLSchemeHandler(rendererHandler, forURLScheme: RendererBundleSchemeHandler.scheme)
            coordinator.rendererBundleSchemeHandler = rendererHandler
        } else {
            os_log("Failed to find renderer index.html in bundle", log: coordinator.logger, type: .error)
        }



        #if DEBUG
        webConfiguration.preferences.setValue(true, forKey: "developerExtrasEnabled")
        #endif

        let webView = ResizableWKWebView(frame: .zero, configuration: webConfiguration)
        webView.appearance = NSAppearance(named: .aqua)
        webView.navigationDelegate = coordinator
        webView.canRevealInFinder = { [weak coordinator] in
            coordinator?.currentFileURL?.isFileURL == true
        }
        webView.revealInFinderHandler = { [weak coordinator] in
            guard let url = coordinator?.currentFileURL, url.isFileURL else { return }
            DocumentFinderReveal.revealWithFeedback(url)
        }
        coordinator.currentWebView = webView
        coordinator.errorRegistry.onRecover = { [weak coordinator] incident in
            guard let coordinator else { return }
            if incident.reason == .moduleUnavailable || [.renderer, .source].contains(incident.kind) { coordinator.retryPreview() }
            else if incident.kind == .images { coordinator.chooseImageFolder() }
            else { coordinator.handleOpenInExternalEditor() }
        }
        coordinator.armRendererTimeout()
        
        if coordinator.rendererBundleSchemeHandler != nil {
            let url = RendererBundleSchemeHandler.rendererURL()
            os_log("Loading renderer via custom scheme: %{public}@", log: coordinator.logger, type: .debug, url.absoluteString)
            webView.load(URLRequest(url: url))
        } else {
            os_log("Failed to find index.html in bundle", log: coordinator.logger, type: .error)
            coordinator.showFailure(.rendererResources, recoveryTitle: "Download Latest Version", recovery: { [weak coordinator] in
                let url = URL(string: "https://github.com/xykong/flux-markdown/releases/latest")!
                if !NSWorkspace.shared.open(url) {
                    coordinator?.showFailure(.browser, recoveryTitle: "Copy Link", recovery: {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    })
                }
            })
        }
        
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if let appearance = appearanceMode.nsAppearance {
            webView.appearance = appearance
        } else {
            webView.appearance = nil
        }

        context.coordinator.modelIsTruncated = isTruncated
        context.coordinator.usage.attach(webView, document: fileURL)
        context.coordinator.starReminder = starReminder
        starReminder?.attach(webView, url: fileURL, preview: viewMode == .preview)
        context.coordinator.updateContentsSide(webView: webView, side: contentsSide)
        context.coordinator.updateDefaultCopyFormat(webView: webView, format: defaultCopyFormat)
        context.coordinator.render(webView: webView, content: content, fileURL: fileURL, viewMode: viewMode, appearanceMode: appearanceMode, baseFontSize: baseFontSize, enableMermaid: enableMermaid, enableKatex: enableKatex, enableEmoji: enableEmoji, enableTypst: enableTypst, codeHighlightTheme: codeHighlightTheme, collapseBlockquotesByDefault: collapseBlockquotesByDefault, showLineNumbers: showLineNumbers, showCopyButtons: showCopyButtons)
    }

    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var modelIsTruncated = false
        private var lastRenderedTruncated = false
        private var diskIsTruncated: Bool?
        let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "MarkdownWebView")
        let errorRegistry = RendererErrorRegistry()
        private let blockCopyBridge = BlockCopyBridge()
        private let diagramExportBridge = DiagramExportBridge()
        let usage = UsageTelemetrySession(source: "app")
        func showFailure(_ kind: FailureKind, error: Error? = nil, reason: IncidentReason? = nil, renderingBlocker: FailureKind? = nil, recoveryTitle: String = "Reload", recovery: (() -> Void)? = nil) {
            guard let view = currentWebView else { return }
            let incident = errorRegistry.nativeFailure(kind, error: error, reason: reason, renderingBlocker: renderingBlocker)
            IncidentNotice.attach(to: view, incident: incident, recoveryTitle: recoveryTitle,
                                  recovery: recovery ?? { [weak self] in self?.retryPreview() })
        }
        private func showOpenFailure(_ error: Error, for url: URL, expectedScope: UUID, expectedOrigin: URL) {
            let present: (ErrorIncident) -> Void = { [weak self] incident in
                guard let self,
                      self.errorRegistry.scope == expectedScope,
                      self.currentFileURL == expectedOrigin,
                      let view = self.currentWebView else { return }
                let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: url) {
                    NSDocumentController.shared.openDocument(nil)
                }
                IncidentNotice.attach(to: view, incident: incident, recoveryTitle: recovery.title, recovery: recovery.action)
            }
            if let failure = DocumentOpenSupport.extractDocumentReadFailure(from: error) {
                present(failure.incident)
                return
            }
            DocumentOpenSupport.classifyOpenFailureAsync(error, for: url) { [weak self] kind, reason in
                guard let self,
                      self.errorRegistry.scope == expectedScope,
                      self.currentFileURL == expectedOrigin else { return }
                let incident = self.errorRegistry.nativeFailure(kind, error: error, reason: reason)
                present(incident)
            }
        }
        private func showMathematicalExportFailure(_ kind: FailureKind, scope: UUID) {
            guard errorRegistry.scope == scope else { return }
            showFailure(kind, renderingBlocker: .math, recoveryTitle: "Open in External Editor", recovery: { [weak self] in
                guard self?.errorRegistry.scope == scope else { return }
                self?.handleOpenInExternalEditor()
            })
        }
        private var rendererTimeout: DispatchWorkItem?
        func armRendererTimeout() {
            rendererTimeout?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isWebViewLoaded else { return }
                self.showFailure(.renderer)
            }
            rendererTimeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
        }
        private var selectedImageFolders: Set<URL> = []

        func chooseImageFolder() {
            guard let document = currentFileURL, let window = currentWebView?.window else { return }
            let generation = errorRegistry.scope
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.directoryURL = document.deletingLastPathComponent()
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let folder = panel.url, let self,
                      self.currentFileURL == document, self.errorRegistry.scope == generation else { return }
                self.selectedImageFolders.insert(folder)
                self.retryPreview()
            }
        }

        func retryPreview() {
            guard let webView = currentWebView else { return }
            isWebViewLoaded = false
            if pendingRender == nil {
                let retained = lastRenderedContent
                lastRenderedContent = ""; lastRenderedFeatures = nil
                // Re-render retained disk/model output without feeding it back as a new model edit.
                pendingRender = { [weak self, weak webView] in
                    guard let self, let webView else { return }
                    self.executeRender(webView: webView, content: retained, fileURL: self.currentFileURL, viewMode: self.lastViewMode,
                                       appearanceMode: self.lastAppearanceMode, baseFontSize: self.lastBaseFontSize, enableMermaid: self.lastEnableMermaid,
                                       enableKatex: self.lastEnableKatex, enableEmoji: self.lastEnableEmoji, enableTypst: self.lastEnableTypst,
                                       codeHighlightTheme: self.lastCodeHighlightTheme, collapseBlockquotesByDefault: self.lastCollapseBlockquotesByDefault,
                                       showLineNumbers: self.lastShowLineNumbers, showCopyButtons: self.lastShowCopyButtons, forceFullRender: true)
                }
            }
            armRendererTimeout(); webView.reload()
        }
        weak var starReminder: StarReminderSession?
        var isWebViewLoaded = false
        var pendingRender: (() -> Void)?
        weak var currentWebView: NativeMagnifyingWebView?
        var rendererBundleSchemeHandler: RendererBundleSchemeHandler?
        var currentFileURL: URL?
        var pendingAnchor: String?

        // File monitoring
        private let fileReadVersion = RenderVersionCounter()
        private var fileReadInFlight = false
        private var isExportingPDF = false
        private var fileMonitor: DispatchSourceFileSystemObject?
        private var monitoredFileDescriptor: Int32 = -1
        private var lastKnownFileSize: UInt64 = 0
        private var lastKnownFileModificationDate: Date?
        private var lastViewMode: ViewMode = .preview
        private var lastAppearanceMode: AppearanceMode = .light
        private var contentState = DocumentContentState()
        private var lastRenderedFeatures: RenderFeatureConfiguration?
        private var lastBaseFontSize: Double = 16
        private var lastEnableMermaid: Bool = true
        private var lastEnableKatex: Bool = true
        private var lastEnableEmoji: Bool = true
        private var lastEnableTypst: Bool = true
        private var lastCodeHighlightTheme: String = "default"
        private var lastCollapseBlockquotesByDefault: Bool = false
        private var lastShowCopyButtons = true
        private var lastShowLineNumbers: Bool = true
        private var lastContentsSide: ContentsSidebarSide?
        private var lastDefaultCopyFormat: DefaultCopyFormat?
        private var lastRenderedContent: String = ""
        private var lastRenderedFileURL: URL?
        private var pollingTimer: Timer?
        private let pollingInterval: TimeInterval = 2.0
        private var hasAppliedInitialZoomReset: Bool = false
        private let renderVersion = RenderVersionCounter()
        private var navigationRenderVersion = 0
        private var renderingPositionContent = false

        override init() {
            super.init()
            NotificationCenter.default.addObserver(self,selector:#selector(readingBack),name:Notification.Name("FluxMarkdown.readingBack"),object:nil)
            NotificationCenter.default.addObserver(self,selector:#selector(readingForward),name:Notification.Name("FluxMarkdown.readingForward"),object:nil)
            NotificationCenter.default.addObserver(self,selector:#selector(updateReadingJourney),name:ReadingJourneyStore.changed,object:nil)
            NotificationCenter.default.addObserver(self,selector:#selector(restoreReadingJourney),name:ReadingJourneyStore.restore,object:nil)
            NotificationCenter.default.addObserver(self, selector: #selector(handlePositionRequest),
                                                   name: DocumentPositionStore.notification, object: nil)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleToggleSearch),
                name: .toggleSearch,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleExportHTML),
                name: .exportHTML,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleExportPDF),
                name: .exportPDF,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleToggleHelp),
                name: .toggleHelp,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleZoomIn),
                name: .zoomIn,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleZoomOut),
                name: .zoomOut,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleResetZoom),
                name: .resetZoom,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleReloadFile),
                name: .reloadFile,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleOpenInExternalEditor),
                name: .openInExternalEditor,
                object: nil
            )
        }
        
        deinit {
            NotificationCenter.default.removeObserver(self)
            stopFileMonitoring()
        }
        
        @objc private func readingBack(){if let webView=currentWebView,webView.window?.isKeyWindow==true{webView.evaluateJavaScript("window.navigateReadingHistory?.(-1)",completionHandler:nil)}}
        @objc private func readingForward(){if let webView=currentWebView,webView.window?.isKeyWindow==true{webView.evaluateJavaScript("window.navigateReadingHistory?.(1)",completionHandler:nil)}}
        @objc private func updateReadingJourney() { if let webView=currentWebView{ReadingJourneyBridge.update(webView)} }
        @objc private func restoreReadingJourney(_ notification:Notification) {
            guard let url=notification.object as? URL,let currentFileURL,
                  ReadingJourneyStore.path(url)==ReadingJourneyStore.path(currentFileURL),!renderingPositionContent,
                  let webView=currentWebView else{return}
            ReadingJourneyBridge.restore(webView,url:url)
        }

        @objc private func handlePositionRequest(_ notification: Notification) {
            guard let url = notification.object as? URL, let currentFileURL,
                  url.standardizedFileURL.resolvingSymlinksInPath() == currentFileURL.standardizedFileURL.resolvingSymlinksInPath(),
                  isWebViewLoaded, !renderingPositionContent, let webView = currentWebView else { return }
            applyPendingPosition(in: webView, for: currentFileURL)
        }

        private func applyPendingPosition(in webView: WKWebView, for fileURL: URL) {
            if let window = webView.window { WindowAccessor.applyPendingSearchPlacement(to: window, for: fileURL) }
            let position = DocumentPositionStore.shared.consume(for: fileURL)
                ?? PendingAnchorStore.shared.consume(for: fileURL.path).map { DocumentPosition.anchor($0) }
            if let position {
                webView.callAsyncJavaScript("return window.navigateDocumentPosition(target);",
                                           arguments: ["target": position.arguments], in: nil, in: .page) { [weak self] result in
                    if case .failure(let error) = result {
                        os_log("Position navigation failed: %{public}@", log: self?.logger ?? .default, type: .error, error.localizedDescription)
                    }
                    if case .success(let value) = result {
                        os_log("Position navigation found target=%{public}d", log: self?.logger ?? .default, type: .info, (value as? Bool) == true ? 1 : 0)
                    }
                }
            }
            if DocumentPositionStore.searchRequests.consume(for: fileURL) != nil {
                webView.window?.makeFirstResponder(webView)
                webView.evaluateJavaScript("window.showSearch && window.showSearch();") { [weak self] _, error in
                    if let error {
                        os_log("Document search failed: %{public}@", log: self?.logger ?? .default,
                               type: .error, error.localizedDescription)
                    }
                }
            }
        }

        @objc func handleToggleSearch() {
            guard let webView = currentWebView,
                  webView.window?.isKeyWindow == true else { return }
            let js = "window.toggleSearch();"
            webView.evaluateJavaScript(js) { [weak self] _, error in
                if let error = error {
                    os_log("Failed to toggle search: %{public}@", log: self?.logger ?? .default, type: .error, error.localizedDescription)
                }
            }
        }

        @objc func handleToggleHelp() {
            guard let webView = currentWebView,
                  webView.window?.isKeyWindow == true else { return }
            webView.evaluateJavaScript("window.toggleHelp();", completionHandler: nil)
        }

        @objc func handleZoomIn() {
            guard let webView = currentWebView,
                  webView.window?.isKeyWindow == true else { return }
            webView.stepReadingZoom(0.1)
        }

        @objc func handleZoomOut() {
            guard let webView = currentWebView,
                  webView.window?.isKeyWindow == true else { return }
            webView.stepReadingZoom(-0.1)
        }

        @objc func handleResetZoom() {
            guard let webView = currentWebView,
                  let window = webView.window,
                  window.isKeyWindow || window.windowController?.document === NSDocumentController.shared.currentDocument else { return }
            webView.stepReadingZoom()
            NotificationCenter.default.post(name: .resetZoomCompleted, object: window)
            os_log("🔵 readingZoom reset to 1.0", log: logger, type: .debug)
        }

        @objc func handleReloadFile() {
            guard let webView = currentWebView,
                  let window = webView.window,
                  window.isKeyWindow || window.windowController?.document === NSDocumentController.shared.currentDocument,
                  let url = currentFileURL else { return }
            os_log("🔄 Manual reload triggered: %{private}@", log: logger, type: .default, url.lastPathComponent)
            webView.evaluateJavaScript("window.clearDiffMarks && window.clearDiffMarks();", completionHandler: nil)
            reloadFromDisk(url: url, force: true) { success in
                NotificationCenter.default.post(name: success ? .reloadFileSucceeded : .reloadFileFailed, object: window)
            }
        }

        @objc func handleOpenInExternalEditor() {
            guard let webView = currentWebView,
                  webView.window?.isKeyWindow == true,
                  let url = currentFileURL else { return }
            let task = Process()
            task.launchPath = "/usr/bin/open"
            task.arguments = ["-t", url.path]
            task.terminationHandler = { [weak self] process in
                guard process.terminationStatus != 0 else { return }
                DispatchQueue.main.async {
                    guard let self, self.currentFileURL == url else { return }
                    self.showDestinationFailure(url)
                }
            }
            do {
                try task.run()
            } catch {
                os_log("Failed to open in external editor: %{public}@", log: logger, type: .error, error.localizedDescription)
                        showFailure(.link, error: error, recoveryTitle: "Try Again", recovery: { [weak self] in self?.handleOpenInExternalEditor() })
            }
        }

        @objc func handleExportHTML() {
            guard let webView = currentWebView,
                  let win = webView.window,
                  win.isKeyWindow || win.windowController?.document === NSDocumentController.shared.currentDocument else { return }
            starReminder?.cancelOpportunity()
            let exportScope = errorRegistry.scope
            exportHTML(webView: webView) { [weak self] result in
                DispatchQueue.main.async {
                    guard self?.errorRegistry.scope == exportScope else { return }
                    let htmlString: String
                    switch result {
                    case .success(let html): htmlString = html
                    case .failure(.mathematics):
                        self?.showMathematicalExportFailure(.exportHTML, scope: exportScope)
                        return
                    case .failure(.other(let error)):
                        self?.showFailure(.exportHTML, error: error, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportHTML() })
                        return
                    }
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.html]
                    panel.nameFieldStringValue = self?.defaultExportFilename(extension: "html") ?? "export.html"
                    panel.begin { response in
                        guard response == .OK, let url = panel.url else { return }
                        do {
                            try htmlString.write(to: url, atomically: true, encoding: .utf8)
                            os_log("Exported HTML to: %{private}@", log: self?.logger ?? .default, type: .default, url.path)
                        } catch {
                            os_log("Failed to write HTML: %{public}@", log: self?.logger ?? .default, type: .error, error.localizedDescription)
                        self?.showFailure(.exportHTML, error: error, recoveryTitle: "Choose Another Folder", recovery: { [weak self] in self?.handleExportHTML() })
                        }
                    }
                }
            }
        }
        
        @objc func handleExportPDF() {
            guard !isExportingPDF,
                  let webView = currentWebView,
                  let win = webView.window,
                  win.isKeyWindow || win.windowController?.document === NSDocumentController.shared.currentDocument else { return }

            starReminder?.cancelOpportunity()
            let effectiveFontSize = AppearancePreference.shared.baseFontSize * webView.readingZoom

            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = defaultExportFilename(extension: "pdf")
            if let fileURL = currentFileURL {
                panel.directoryURL = fileURL.deletingLastPathComponent()
            }

            let accessory = PDFFontSizeAccessoryView(initialFontSize: effectiveFontSize)
            panel.accessoryView = accessory.view

            panel.begin { [weak self] response in
                guard let self, response == .OK, let saveURL = panel.url else { return }
                self.exportPDF(webView: webView, to: saveURL, fontSize: accessory.fontSize)
            }
        }
        
        private func defaultExportFilename(extension ext: String) -> String {
            guard let fileURL = currentFileURL else { return "export.\(ext)" }
            return fileURL.deletingPathExtension().lastPathComponent + ".\(ext)"
        }
        
        func updateContentsSide(webView: WKWebView, side: ContentsSidebarSide) {
            guard lastContentsSide != side else { return }
            lastContentsSide = side
            guard isWebViewLoaded else { return }
            webView.evaluateJavaScript("window.setContentsSide('\(side.rawValue)');") { [weak self] _, error in
                if let error {
                    os_log("Contents side update failed: %{public}@", log: self?.logger ?? .default, type: .error, error.localizedDescription)
                }
            }
        }

        func updateDefaultCopyFormat(webView: WKWebView, format: DefaultCopyFormat) {
            guard lastDefaultCopyFormat != format else { return }
            lastDefaultCopyFormat = format
            guard isWebViewLoaded else { return }
            webView.evaluateJavaScript("window.setDefaultCopyFormat && window.setDefaultCopyFormat('\(format.rawValue)');", completionHandler: nil)
        }

        func teardown(webView: WKWebView) {
            stopFileMonitoring()
            usage.stop()
            rendererTimeout?.cancel()
            rendererTimeout = nil
            webView.navigationDelegate = nil
            WebRendererHost.removeMessageHandlers(from: webView.configuration.userContentController, names: WebRendererHost.appMessageHandlers)
            NotificationCenter.default.removeObserver(self)
            currentWebView = nil
        }

        func render(webView: WKWebView, content: String, fileURL: URL?, viewMode: ViewMode, appearanceMode: AppearanceMode, baseFontSize: Double, enableMermaid: Bool, enableKatex: Bool, enableEmoji: Bool, enableTypst: Bool, codeHighlightTheme: String, collapseBlockquotesByDefault: Bool, showLineNumbers: Bool = false, showCopyButtons: Bool = true) {
            let content = contentState.resolve(modelText: content, fileURL: fileURL)
            lastAppearanceMode = appearanceMode
            lastBaseFontSize = baseFontSize
            lastEnableMermaid = enableMermaid
            lastEnableKatex = enableKatex
            lastEnableEmoji = enableEmoji
            lastEnableTypst = enableTypst
            lastCodeHighlightTheme = codeHighlightTheme

            if fileURL != currentFileURL {
                navigationRenderVersion += 1
                diskIsTruncated = nil
                selectedImageFolders.removeAll()
                currentFileURL = fileURL
                startFileMonitoring()
                (webView as? NativeMagnifyingWebView)?.readingZoom = AppearancePreference.shared.zoomLevel
            }

            pendingRender = { [weak self] in
                self?.executeRender(webView: webView, content: content, fileURL: fileURL, viewMode: viewMode, appearanceMode: appearanceMode, baseFontSize: baseFontSize, enableMermaid: enableMermaid, enableKatex: enableKatex, enableEmoji: enableEmoji, enableTypst: enableTypst, codeHighlightTheme: codeHighlightTheme, collapseBlockquotesByDefault: collapseBlockquotesByDefault, showLineNumbers: showLineNumbers, showCopyButtons: showCopyButtons)
            }

            if isWebViewLoaded {
                pendingRender?()
                pendingRender = nil
            } else {
                os_log("Coordinator: WebView not ready, queuing render", log: logger, type: .debug)
            }
        }

        private func executeRender(webView: WKWebView, content: String, fileURL: URL?, viewMode: ViewMode, appearanceMode: AppearanceMode, baseFontSize: Double, enableMermaid: Bool, enableKatex: Bool, enableEmoji: Bool, enableTypst: Bool, codeHighlightTheme: String, collapseBlockquotesByDefault: Bool, showLineNumbers: Bool = false, showCopyButtons: Bool = true, forceFullRender: Bool = false) {
            let features = RenderFeatureConfiguration(fontSize: baseFontSize, mermaid: enableMermaid, katex: enableKatex, emoji: enableEmoji, typst: enableTypst, codeTheme: codeHighlightTheme)
            let onlyThemeChanged = RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
                forceFullRender: forceFullRender,
                isPreviewMode: viewMode == .preview,
                wasPreviewMode: lastViewMode == .preview,
                renderingPositionContent: renderingPositionContent,
                contentUnchanged: content == lastRenderedContent,
                fileURLUnchanged: fileURL == lastRenderedFileURL,
                truncatedUnchanged: lastRenderedTruncated == (diskIsTruncated ?? modelIsTruncated),
                featuresUnchanged: lastRenderedFeatures == features,
                presentationUnchanged: collapseBlockquotesByDefault == lastCollapseBlockquotesByDefault
                    && showLineNumbers == lastShowLineNumbers
                    && showCopyButtons == lastShowCopyButtons
            )
            if onlyThemeChanged {
                os_log("🔵 FAST PATH: only theme changed, viewMode=%{public}@ lastViewMode=%{public}@", log: logger, type: .debug, String(describing: viewMode), String(describing: lastViewMode))
                let theme: String
                switch appearanceMode {
                case .dark:   theme = "dark"
                case .light:  theme = "light"
                case .system: theme = "system"
                }
                lastAppearanceMode = appearanceMode
                webView.evaluateJavaScript("window.updateTheme('\(theme)');") { [weak self] _, error in
                    if let error = error {
                        os_log("JS updateTheme error: %{public}@", log: self?.logger ?? .default, type: .error, error.localizedDescription)
                    }
                }
                return
            }

            os_log("🟡 FULL RENDER: viewMode=%{public}@ lastViewMode was=%{public}@", log: logger, type: .debug, String(describing: viewMode), String(describing: lastViewMode))
            // Capture previous content for diff animation before overwriting
            let previousContent = lastRenderedContent
            lastRenderedContent = content
            lastRenderedTruncated = diskIsTruncated ?? modelIsTruncated
            lastRenderedFeatures = features
            lastRenderedFileURL = fileURL
            lastViewMode = viewMode
            lastCollapseBlockquotesByDefault = collapseBlockquotesByDefault
            lastShowLineNumbers = showLineNumbers
            lastShowCopyButtons = showCopyButtons

            let preparedContent = WebRendererHost.prepareRenderContent(content, for: fileURL, isSourceView: viewMode == .source)
            guard let contentData = try? JSONSerialization.data(withJSONObject: [preparedContent], options: []),
                  let contentJsonArray = String(data: contentData, encoding: .utf8) else {
                os_log("Failed to encode content", log: logger, type: .error)
                return
            }

            let safeContentArg = String(contentJsonArray.dropFirst().dropLast())

            let imageFolders = fileURL.map { [$0.deletingLastPathComponent()] + Array(selectedImageFolders) } ?? []
            if let handler = webView.configuration.urlSchemeHandler(forURLScheme: "local-md") as? LocalSchemeHandler {
                handler.baseDirectory = fileURL?.deletingLastPathComponent()
                handler.allowedFileURLs = fileURL.flatMap { url in
                    url.pathExtension.lowercased() == "tsv" ? nil : MarkdownImageDataCollector.referencedLocalImageURLs(
                        from: url, content: content, limits: .hostApp, absoluteImageFolders: imageFolders)
                } ?? []
            }
            let feedbackGeneration = errorRegistry.beginDocument()
            errorRegistry.sourceContext = { (content, fileURL) }
            ErrorFeedback.capture(.renderer, phase: .started, scope: errorRegistry.scope)
            webView.evaluateJavaScript("window.setFeedbackGeneration && window.setFeedbackGeneration('\(feedbackGeneration)');", completionHandler: nil)
            for notice in webView.subviews.compactMap({ $0 as? IncidentNotice }) { notice.removeFromSuperview() }
            var options: [String: Any] = ["context": "app"]

            if let url = fileURL {
                let baseUrlString = url.deletingLastPathComponent().path
                options.merge(ReadingJourneyBridge.options(for:url)){_,new in new}
                options["filename"] = url.lastPathComponent
                options["baseUrl"] = baseUrlString
                options["canChooseImageFolder"] = true
                if url.pathExtension.lowercased() != "tsv" {
                    // SVG metadata is needed to choose a readable intrinsic size.
                    // Raster images stay on the existing bounded local scheme.
                    options["imageData"] = MarkdownImageDataCollector.collectImageData(
                        from: url, content: content, limits: .hostApp, fileExtensions: ["svg"], absoluteImageFolders: imageFolders)
                }
            }

            let theme = WebRendererHost.resolvedTheme(for: webView)
            options["theme"] = theme

            options["fontSize"] = baseFontSize
            options["codeHighlightTheme"] = codeHighlightTheme
            options["enableMermaid"] = enableMermaid
            options["enableKatex"] = enableKatex
            options["enableEmoji"] = enableEmoji
            options["enableTypst"] = enableTypst
            options["collapseBlockquotes"] = collapseBlockquotesByDefault
            options["showLineNumbers"] = showLineNumbers
            options["showCopyButtons"] = showCopyButtons
            options["defaultCopyFormat"] = AppearancePreference.shared.defaultCopyFormat.rawValue
            options["contentsSide"] = AppearancePreference.shared.contentsSide.rawValue
            options["uiLanguage"] = AppearancePreference.shared.uiLanguage
            options["renderVersion"] = renderVersion.next()
            if fileURL?.pathExtension.lowercased() == "tsv" {
                options["format"] = "tsv"
                options["isTruncated"] = diskIsTruncated ?? modelIsTruncated
            }

            if !previousContent.isEmpty && previousContent != content {
                options["prevContent"] = previousContent
            }
            
            guard let optionsData = try? JSONSerialization.data(withJSONObject: options, options: []),
                  let optionsJson = String(data: optionsData, encoding: .utf8) else {
                os_log("Failed to encode options", log: logger, type: .error)
                return
            }
            
            let js: String
            if viewMode == .source {
                let themeStr = theme == "dark" ? "dark" : "light"
                if !previousContent.isEmpty && previousContent != content,
                   let prevData = try? JSONSerialization.data(withJSONObject: [previousContent]),
                   let prevJson = String(data: prevData, encoding: .utf8) {
                    let safePrevArg = String(prevJson.dropFirst().dropLast())
                    js = "window.renderSource(\(safeContentArg), \"\(themeStr)\", \(safePrevArg), \(optionsJson));"
                } else {
                    js = "window.renderSource(\(safeContentArg), \"\(themeStr)\", undefined, \(optionsJson));"
                }
                os_log("🔴 Calling renderSource", log: logger, type: .debug)
            } else {
                js = "window.renderMarkdown(\(safeContentArg), \(optionsJson));"
                os_log("🟢 Calling renderMarkdown", log: logger, type: .debug)
            }
            
            webView.evaluateJavaScript("window.clearDiffMarks && window.clearDiffMarks();", completionHandler: nil)
            navigationRenderVersion += 1
            let generation = navigationRenderVersion
            renderingPositionContent = true
            starReminder?.rendering()
            usage.rendering()
            webView.callAsyncJavaScript("return " + js, arguments: [:], in: nil, in: .page) { [weak self] result in
                guard let self, generation == self.navigationRenderVersion,
                      self.currentFileURL == fileURL else { return }
                self.renderingPositionContent = false
                if case .failure(let error) = result {
                    self.lastRenderedFeatures = nil
                    os_log("JS render failed: %{public}@", log: self.logger, type: .error, error.localizedDescription)
                        self.showFailure(.renderer, error: error)
                    return
                }
                self.starReminder?.rendered()
                self.usage.rendered()
                if let fileURL { ReadingJourneyBridge.restore(webView,url:fileURL);self.applyPendingPosition(in: webView, for: fileURL) }
                ReadingJourneyBridge.update(webView)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            os_log("WebView didFinish navigation", log: logger, type: .debug)
        }

        /// Scroll to an anchor in the given WebView using the same five-level fuzzy matching
        /// logic as `findElementByAnchor` in the JS renderer.
        private func scrollToAnchor(_ anchor: String, in webView: WKWebView) {
            guard let anchorData = try? JSONSerialization.data(withJSONObject: [anchor]),
                  let anchorArg = String(data: anchorData, encoding: .utf8) else { return }
            let js = """
                (function() {
                    var id = \(anchorArg)[0];
                    function compress(s){ return s.replace(/-+/g,'-'); }
                    function unify(s){ return s.replace(/[_-]/g,'~'); }
                    function stripH(s){ return s.toLowerCase().replace(/-/g,''); }
                    function stripHU(s){ return s.toLowerCase().replace(/[-_]/g,''); }
                    var all = document.querySelectorAll('[id]');
                    var el = document.getElementById(id);
                    var l2=compress(id), l3=unify(l2), l4=stripH(id), l5=stripHU(id);
                    if(!el) for(var i=0;i<all.length;i++){ var aid=all[i].getAttribute('id'); if(compress(aid)===l2){el=all[i];break;} }
                    if(!el) for(var i=0;i<all.length;i++){ var aid=all[i].getAttribute('id'); if(unify(compress(aid))===l3){el=all[i];break;} }
                    if(!el) for(var i=0;i<all.length;i++){ var aid=all[i].getAttribute('id'); if(stripH(aid)===l4){el=all[i];break;} }
                    if(!el) for(var i=0;i<all.length;i++){ var aid=all[i].getAttribute('id'); if(stripHU(aid)===l5){el=all[i];break;} }
                    if(el){ el.scrollIntoView({behavior:'smooth',block:'start'}); }
                })();
                """
            webView.evaluateJavaScript(js) { [weak self] _, error in
                if let error = error {
                    os_log("🔴 scrollToAnchor failed: %{public}@", log: self?.logger ?? .default, type: .error, error.localizedDescription)
                } else {
                    os_log("🟢 scrollToAnchor: %{public}@", log: self?.logger ?? .default, type: .default, anchor)
                }
            }
        }
        
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            os_log("WebView didStartProvisionalNavigation", log: logger, type: .debug)
        }
        
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            os_log("WebView didFail navigation: %{public}@", log: logger, type: .error, error.localizedDescription)
                        showFailure(.renderer, error: error)
        }
        
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            os_log("WebView didFailProvisionalNavigation: %{public}@", log: logger, type: .error, error.localizedDescription)
                        showFailure(.renderer, error: error)
        }
        
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            os_log("🔴 WebView WebContent process terminated! Attempting reload...", log: logger, type: .error)
            showFailure(.renderer)
        }
        
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard RendererBridgePolicy.accepts(message) else { return }
            if message.name == "diagramAction" {
                let generation=errorRegistry.scope.uuidString
                diagramExportBridge.handle(message,generation:generation,fileURL:currentFileURL,quickLook:false,isCurrent:{[weak self] in self?.errorRegistry.scope.uuidString==generation},reload:{[weak self] in self?.handleReloadFile()});return
            }
            if message.name == "readingJourney" {ReadingJourneyBridge.handle(message,url:currentFileURL,generation:errorRegistry.scope.uuidString,allowNavigation:true);return}
            if message.name == "blockCopy" { blockCopyBridge.handle(message, generation: errorRegistry.scope.uuidString, enabled: AppearancePreference.shared.showCopyButtons); return }
            if message.name == "errorFeedback" { errorRegistry.handle(message.body); return }
            if message.name == "logger", let body = message.body as? String {
                os_log("JS Log: %{private}@", log: logger, type: .debug, body)
                
                if body == "rendererReady" {
                    rendererTimeout?.cancel()
                    os_log("Coordinator: Renderer Handshake Received!", log: logger, type: .default)
                    if !isWebViewLoaded {
                        isWebViewLoaded = true
                        if !hasAppliedInitialZoomReset {
                            hasAppliedInitialZoomReset = true
                            if let webView = message.webView as? NativeMagnifyingWebView {
                                webView.readingZoom = AppearancePreference.shared.zoomLevel
                                os_log("🔵 Initial readingZoom restored to %.2f at rendererReady", log: logger, type: .debug, webView.readingZoom)
                            }
                        }
                        pendingRender?()
                        pendingRender = nil
                    }
                }
            } else if message.name == "readingToolsLayout" {
                let inset = ReadingToolbarLayout.trailingInset(body: message.body, zoom: 1)
                NotificationCenter.default.post(name: ReadingToolbarLayout.notification, object: currentFileURL, userInfo: ["inset": inset])
            } else if message.name == "linkClicked", let href = message.body as? String {
                os_log("🔵 Link clicked from JS: %{private}@", log: logger, type: .default, href)
                handleLinkClick(href: href)
            }
        }
        
        func exportHTML(webView: WKWebView, completion: @escaping (Result<String, RendererExportFailure>) -> Void) {
            webView.callAsyncJavaScript(RendererExportPreparation.htmlScript, arguments: [:], in: nil, in: .page) { [weak self] outcome in
                if case .failure(let error) = outcome {
                    os_log("exportHTML JS error: %{public}@", log: self?.logger ?? .default, type: .error, error.localizedDescription)
                    completion(.failure(.other(error)))
                } else if case .success(let result) = outcome, RendererExportPreparation.decode(result) == .mathematics {
                    completion(.failure(.mathematics))
                } else if case .success(let result) = outcome,
                          case .ready(let renderedHTML)? = RendererExportPreparation.decode(result), var html = renderedHTML {
                    // Convert local file URLs (e.g. file:///... or local-md://...) in src and srcset
                    // to base64 inline data URIs so exported HTML stays self-contained offline.
                    do {
                        let handler = webView.configuration.urlSchemeHandler(forURLScheme: "local-md") as? LocalSchemeHandler
                        let maxInlineBytes = Int(handler?.limits.maxImageBytes ?? MarkdownImageDataCollector.Limits.hostApp.maxImageBytes)
                        func inlineDataURI(for rawTarget: String) -> String? {
                            guard let handler else { return nil }
                            let unescaped = rawTarget.replacingOccurrences(of: "&amp;", with: "&")
                            let resourceURL: URL? = URL(string: "local-md://" + unescaped)
                                ?? ("local-md://" + unescaped).addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
                            guard let resourceURL,
                                  let fileURL = handler.resolveContainedFileURL(from: resourceURL),
                                  let mimeType = MarkdownImageDataCollector.mimeType(for: fileURL),
                                  let data = try? BoundedFileReader.read(fileURL, maxBytes: maxInlineBytes) else {
                                return nil
                            }
                            return "data:\(mimeType);base64,\(data.base64EncodedString())"
                        }

                        // Match any local-md:// or file:// image URI inside src="..." or srcset="..."
                        let pattern = #"(?:file|local-md)://([^\s"',]+)"#
                        let regex = try NSRegularExpression(pattern: pattern, options: [])
                        let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: html.utf16.count))
                        for match in matches.reversed() {
                            guard let swiftRange = Range(match.range(at: 1), in: html),
                                  let fullRange = Range(match.range, in: html),
                                  let dataURI = inlineDataURI(for: String(html[swiftRange])) else { continue }
                            html.replaceSubrange(fullRange, with: dataURI)
                        }
                    } catch {
                        os_log("exportHTML regex error: %{public}@", log: self?.logger ?? .default, type: .error, error.localizedDescription)
                    }
                    
                    completion(.success(html))
                } else {
                    completion(.failure(.other(nil)))
                }
            }
        }
        
        func exportPDF(webView: WKWebView, to destinationURL: URL, fontSize: Double? = nil) {
            guard !isExportingPDF else { return }
            guard webView.window != nil else {
                os_log("exportPDF: webView has no window", log: logger, type: .error)
                return
            }

            isExportingPDF = true
            let resolvedSize = fontSize ?? (AppearancePreference.shared.baseFontSize * ((webView as? NativeMagnifyingWebView)?.readingZoom ?? 1))
            let exportScope = errorRegistry.scope
            webView.callAsyncJavaScript(RendererExportPreparation.pdfScript, arguments: ["fontSize":resolvedSize], in: nil, in: .page) { [weak self] result in
                guard let self else { return }
                guard self.errorRegistry.scope == exportScope else {
                    self.isExportingPDF = false
                    return
                }
                if case .failure(let error) = result {
                    self.isExportingPDF = false
                    os_log("exportPDF: failed to inject font-size variable: %{public}@",
                           log: self.logger, type: .error, error.localizedDescription)
                    self.showFailure(.exportPDF, error: error, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportPDF() })
                    return
                }
                guard case .success(let value) = result, let preparation = RendererExportPreparation.decode(value) else {
                    self.isExportingPDF = false
                    self.showFailure(.exportPDF, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportPDF() })
                    return
                }
                if preparation == .mathematics {
                    self.isExportingPDF = false
                    self.showMathematicalExportFailure(.exportPDF, scope: exportScope)
                    return
                }
                self.runPrintOperation(webView: webView, to: destinationURL)
            }
        }

        private func runPrintOperation(webView: WKWebView, to destinationURL: URL) {
            guard let window = webView.window else {
                isExportingPDF = false
                os_log("exportPDF: webView has no window when starting print operation", log: logger, type: .error)
                showFailure(.exportPDF, recoveryTitle: "Choose Another Folder", recovery: { [weak self] in self?.handleExportPDF() })
                return
            }

            let log = self.logger
            WebRendererHost.exportPDF(from: webView, in: window, to: destinationURL) { [weak self] success in
                self?.isExportingPDF = false
                if success {
                    os_log("Exported PDF to: %{private}@", log: log, type: .default, destinationURL.path)
                } else {
                    os_log("exportPDF: NSPrintOperation failed", log: log, type: .error)
                    self?.showFailure(.exportPDF, recoveryTitle: "Choose Another Folder", recovery: { [weak self] in self?.handleExportPDF() })
                }
            }
        }

        private func startFileMonitoring() {
            stopFileMonitoring()

            guard let url = currentFileURL else { return }

            // Seed known file metadata before starting polling so opening a document
            // does not trigger a spurious reload 2 seconds later.
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
                lastKnownFileSize = attrs[.size] as? UInt64 ?? 0
                lastKnownFileModificationDate = attrs[.modificationDate] as? Date
            }

            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else {
                os_log("🔴 Cannot open file for monitoring, using polling only: %{private}@", log: logger, type: .error, url.path)
                startPollingTimer()
                return
            }
            monitoredFileDescriptor = fd

            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .delete, .rename],
                queue: .main
            )

            source.setEventHandler { [weak self] in
                guard let self else { return }
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.rename) {
                    os_log("🟡 File replaced/renamed — restarting monitor: %{private}@",
                           log: self.logger, type: .debug, url.path)
                    self.stopDispatchMonitor()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        guard let self else { return }
                        self.startFileMonitoring()
                        self.reloadFromDisk(url: url)
                    }
                    return
                }
                self.handleFileChange()
            }

            source.setCancelHandler { [weak self] in
                guard let self, self.monitoredFileDescriptor >= 0 else { return }
                close(self.monitoredFileDescriptor)
                self.monitoredFileDescriptor = -1
            }

            source.resume()
            fileMonitor = source
            os_log("🟢 File monitoring started: %{private}@", log: logger, type: .default, url.path)

            startPollingTimer()
        }

        private func stopDispatchMonitor() {
            fileMonitor?.cancel()
            fileMonitor = nil
        }

        private func stopFileMonitoring() {
            fileReadVersion.next()
            fileReadInFlight = false
            stopDispatchMonitor()
            stopPollingTimer()
        }

        private func startPollingTimer() {
            stopPollingTimer()
            pollingTimer = Timer.scheduledTimer(
                withTimeInterval: pollingInterval,
                repeats: true
            ) { [weak self] _ in
                self?.pollFileForChanges()
            }
        }

        private func stopPollingTimer() {
            pollingTimer?.invalidate()
            pollingTimer = nil
        }

        private func pollFileForChanges() {
            guard let url = currentFileURL else { return }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return }
            let newSize = attrs[.size] as? UInt64 ?? 0
            let newMtime = attrs[.modificationDate] as? Date
            guard FileMonitorHelpers.shouldReload(
                newSize: newSize, newMtime: newMtime,
                knownSize: lastKnownFileSize, knownMtime: lastKnownFileModificationDate
            ) else { return }
            os_log("🟢 [poll] File changed, re-rendering: %{private}@", log: logger, type: .default, url.path)
            reloadFromDisk(url: url)
        }

        private func reloadFromDisk(url: URL, force: Bool = false, completion: ((Bool) -> Void)? = nil) {
            if fileReadInFlight && !force { return }
            fileReadInFlight = true
            let generation = fileReadVersion.next()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result { () -> (String, [FileAttributeKey: Any], Bool) in
                    if url.pathExtension.lowercased() == "tsv" {
                        let preview = try PreviewFileReader.read(url)
                        return (preview.content, try FileManager.default.attributesOfItem(atPath: url.path), preview.isTruncated)
                    }
                    let data = try BoundedFileReader.read(url, maxBytes: BoundedFileReader.documentLimit)
                    let text = try DocumentTextDecoder.decode(data).text
                    return (text, try FileManager.default.attributesOfItem(atPath: url.path), false)
                }
                DispatchQueue.main.async {
                    guard let self, self.fileReadVersion.isCurrent(generation), self.currentFileURL == url else { completion?(false); return }
                    self.fileReadInFlight = false
                    do {
                        let (newContent, attrs, truncated) = try result.get()
                        self.diskIsTruncated = truncated
                        self.contentState.receivedDiskText(newContent, for: url)
                        self.lastKnownFileSize = attrs[.size] as? UInt64 ?? 0
                        self.lastKnownFileModificationDate = attrs[.modificationDate] as? Date
                        guard let webView = self.currentWebView else { completion?(false); return }
                        let runReloadRender = { [weak self, weak webView] in
                            guard let self, let webView else { return }
                            self.executeRender(
                                webView: webView,
                                content: newContent,
                                fileURL: url,
                                viewMode: self.lastViewMode,
                                appearanceMode: self.lastAppearanceMode,
                                baseFontSize: self.lastBaseFontSize,
                                enableMermaid: self.lastEnableMermaid,
                                enableKatex: self.lastEnableKatex,
                                enableEmoji: self.lastEnableEmoji,
                                enableTypst: self.lastEnableTypst,
                                codeHighlightTheme: self.lastCodeHighlightTheme,
                                collapseBlockquotesByDefault: self.lastCollapseBlockquotesByDefault,
                                showLineNumbers: self.lastShowLineNumbers,
                                showCopyButtons: self.lastShowCopyButtons,
                                forceFullRender: true
                            )
                        }
                        if self.isWebViewLoaded {
                            runReloadRender()
                        } else {
                            self.pendingRender = runReloadRender
                        }
                        completion?(true)
                    } catch {
                        os_log("Reload failed: %{public}@", log: self.logger, type: .error, error.localizedDescription)
                        self.showFailure(.reload, error: error, recoveryTitle: "Try Again", recovery: { [weak self] in self?.reloadFromDisk(url: url, force: true) })
                        completion?(false)
                    }
                }
            }
        }

        private func handleFileChange() {
            guard let url = currentFileURL else { return }
            reloadFromDisk(url: url)
        }

        private func showDestinationFailure(_ url: URL) {
            showFailure(.link, recoveryTitle: "Copy Link", recovery: {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(LinkNavigation.clipboardText(for: url), forType: .string)
            })
        }
        private func handleLinkClick(href: String) {
            if href == GitHubStar.repository.absoluteString {
                GitHubStar.showRepository()
                return
            }
            if href.starts(with: "http://") || href.starts(with: "https://") {
                if let url = URL(string: href) {
                    os_log("🔵 Opening external URL: %{private}@", log: logger, type: .default, href)
                    if !NSWorkspace.shared.open(url) { showDestinationFailure(url) }
                }
                return
            }
            
            guard let fileURL = currentFileURL else {
                os_log("🔴 Cannot resolve relative path: no current file URL", log: logger, type: .error)
                return
            }
            
            // Editor-style `path:line[:column]` targets (issue #71) resolve to their file
            // plus a source line; plain local links keep their previous behavior.
            guard let link = LinkNavigation.resolveLocalLink(href: href, relativeTo: fileURL) else { return }
            let targetURL = link.url
            let fragment = link.fragment
            
            os_log("🔵 Opening local file: %{private}@ anchor: %{private}@ line: %{public}@ (href: %{private}@)",
                   log: logger, type: .default, targetURL.path, fragment ?? "(none)",
                   link.line.map(String.init) ?? "(none)", href)
            
            switch LinkNavigation.action(for: link) {
            case .openFluxMarkdown(let position):
                let originState = ReadingJourneyStore.shared.state(for: fileURL) ?? .initial
                let expectedScope = errorRegistry.scope
                let expectedOrigin = fileURL
                DocumentOpenSupport.resolveForOpeningAsync(targetURL) { [weak self] result in
                    guard let self,
                          self.errorRegistry.scope == expectedScope,
                          self.currentFileURL == expectedOrigin else { return }
                    switch result {
                    case .failure(let error):
                        self.showOpenFailure(error, for: targetURL, expectedScope: expectedScope, expectedOrigin: expectedOrigin)
                    case .success(let resolvedURL):
                        let id = position.map { DocumentPositionStore.shared.set($0, for: resolvedURL) }
                        NSDocumentController.shared.openDocument(withContentsOf: resolvedURL, display: true) { [weak self] _, _, error in
                            DispatchQueue.main.async {
                                if let error {
                                    if let id { DocumentPositionStore.shared.discard(for: resolvedURL, id: id) }
                                    self?.showOpenFailure(error, for: resolvedURL, expectedScope: expectedScope, expectedOrigin: expectedOrigin)
                                } else {
                                    if let self,
                                       self.errorRegistry.scope == expectedScope,
                                       self.currentFileURL == expectedOrigin {
                                        ReadingJourneyStore.shared.followedLink(from: expectedOrigin, state: originState, to: resolvedURL)
                                    }
                                    NotificationCenter.default.post(name: DocumentPositionStore.notification, object: resolvedURL)
                                }
                            }
                        }
                    }
                }
            case .openExternally:
                if !NSWorkspace.shared.open(targetURL) { showDestinationFailure(targetURL) }
            }
        }
        
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard navigationAction.navigationType == .linkActivated else {
                let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
                let allow = WebRendererHost.allowsNonLinkNavigation(url: navigationAction.request.url, isMainFrame: isMainFrame)
                decisionHandler(allow ? .allow : .cancel)
                return
            }
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }

            if url.scheme == "http" || url.scheme == "https" {
                if !NSWorkspace.shared.open(url) { showDestinationFailure(url) }
                decisionHandler(.cancel)
            } else if url.isFileURL && (url.pathExtension.lowercased() == "md" || url.pathExtension.lowercased() == "tsv") {
                if !NSWorkspace.shared.open(url) { showDestinationFailure(url) }
                decisionHandler(.cancel)
            } else {
                decisionHandler(.cancel)
            }
        }
    }

}

class ResizableWKWebView: NativeMagnifyingWebView {
    private let webUndoManager = UndoManager()

    override var undoManager: UndoManager? {
        webUndoManager
    }

    private var hasSetInitialSize = false
    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "ResizableWKWebView")
    var canRevealInFinder: (() -> Bool)?
    var revealInFinderHandler: (() -> Void)?
    
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        
        var insertIndex = 0
        let findMenuItem = NSMenuItem(
            title: NSLocalizedString("Find...", comment: "Context menu search item"),
            action: #selector(triggerSearch),
            keyEquivalent: "f"
        )
        findMenuItem.keyEquivalentModifierMask = .command
        findMenuItem.target = self
        menu.insertItem(findMenuItem, at: insertIndex)
        insertIndex += 1

        if canRevealInFinder?() == true, revealInFinderHandler != nil {
            let revealMenuItem = NSMenuItem(
                title: NSLocalizedString("Reveal in Finder", comment: "Context menu reveal in Finder item"),
                action: #selector(triggerRevealInFinder),
                keyEquivalent: "r"
            )
            revealMenuItem.keyEquivalentModifierMask = [.command, .option]
            revealMenuItem.target = self
            menu.insertItem(revealMenuItem, at: insertIndex)
            insertIndex += 1
        }
        
        menu.insertItem(NSMenuItem.separator(), at: insertIndex)
    }
    
    @objc func triggerSearch() {
        NotificationCenter.default.post(name: .toggleSearch, object: nil)
    }

    @objc func triggerRevealInFinder() {
        revealInFinderHandler?()
    }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()

        guard !hasSetInitialSize else { return }
        self.window?.minSize = WindowAccessor.minimumRestorableWindowSize
        hasSetInitialSize = true

        self.readingZoom = AppearancePreference.shared.zoomLevel
    }
}


/// Thread-safe store for pending anchor fragments.
// MARK: - PDF Export Accessory View

final class PDFFontSizeAccessoryView {
    let view: NSView
    private let slider: NSSlider
    private let valueLabel: NSTextField

    var fontSize: Double { slider.doubleValue }

    init(initialFontSize: Double) {
        let clamped = max(8, min(72, initialFontSize))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 40))

        let title = NSTextField(labelWithString: NSLocalizedString("Font Size:", comment: ""))
        title.frame = NSRect(x: 16, y: 11, width: 76, height: 18)
        title.alignment = .right

        let sl = NSSlider(frame: NSRect(x: 100, y: 10, width: 200, height: 20))
        sl.minValue = 8
        sl.maxValue = 72
        sl.doubleValue = clamped
        sl.numberOfTickMarks = 0
        sl.allowsTickMarkValuesOnly = false
        sl.isContinuous = true

        let valLabel = NSTextField(labelWithString: "\(Int(clamped)) px")
        valLabel.frame = NSRect(x: 308, y: 11, width: 56, height: 18)
        valLabel.alignment = .left

        container.addSubview(title)
        container.addSubview(sl)
        container.addSubview(valLabel)

        self.slider     = sl
        self.valueLabel = valLabel
        self.view       = container

        sl.target = self
        sl.action = #selector(sliderChanged(_:))
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        valueLabel.stringValue = "\(Int(sender.doubleValue)) px"
    }
}

// MARK: - Pending Anchor Store

/// When the app opens a cross-file md link with an anchor (e.g. `notes.md#section`),
/// the anchor is stored here keyed by file path. The target window's renderer
/// consumes and clears it after the first successful render.
final class PendingAnchorStore {
    static let shared = PendingAnchorStore()
    private var store: [String: String] = [:]
    private let lock = NSLock()

    private init() {}

    func set(anchor: String, for path: String) {
        lock.lock(); defer { lock.unlock() }
        store[path] = anchor
    }

    /// Returns and removes the stored anchor for the given path, or nil if none.
    func consume(for path: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let anchor = store[path] else { return nil }
        store.removeValue(forKey: path)
        return anchor
    }
}
