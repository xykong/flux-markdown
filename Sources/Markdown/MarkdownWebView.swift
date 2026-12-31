import SwiftUI
import AppKit
import WebKit
import os.log
import CoreGraphics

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
    var nativeToolbarWidth: Int = 296
    var starReminder: StarReminderSession? = nil
    var onDiskReload: ((String, Bool, Data?) -> Void)? = nil
    var onReadingToolsTrailingInsetChanged: ((CGFloat) -> Void)? = nil
    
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
        webView.appearance = appearanceMode.nsAppearance
        webView.navigationDelegate = coordinator
        Self.bindRevealInFinder(on: webView, coordinator: coordinator)
        coordinator.currentWebView = webView
        coordinator.attachAppearanceObservation(to: webView)
        coordinator.onReadingToolsTrailingInsetChanged = onReadingToolsTrailingInsetChanged
        coordinator.errorRegistry.onRecover = { [weak coordinator] incident in
            guard let coordinator else { return }
            // WR-02: Dispatch strictly from the immutable recovery action decided alongside the button
            // label, and always require a file-backed document before opening a folder picker.
            if let recoveryAction = incident.recoveryAction {
                switch recoveryAction {
                case .retry:
                    coordinator.retryPreview()
                case .exportHTML:
                    coordinator.handleExportHTML()
                case .chooseImageFolder:
                    if coordinator.currentFileURL != nil {
                        coordinator.chooseImageFolder()
                    } else {
                        coordinator.saveUntitledDocument()
                    }
                case .openDocument:
                    if coordinator.currentFileURL != nil {
                        coordinator.handleOpenInExternalEditor()
                    } else {
                        coordinator.saveUntitledDocument()
                    }
                }
                return
            }
            if incident.reason == .moduleUnavailable || [.renderer, .source].contains(incident.kind) { coordinator.retryPreview() }
            else if incident.reason == .exportLimit { coordinator.handleExportHTML() }
            else if incident.kind == .images && incident.reason != .invalidInput && coordinator.currentFileURL != nil { coordinator.chooseImageFolder() }
            else if coordinator.currentFileURL != nil { coordinator.handleOpenInExternalEditor() }
            else { coordinator.saveUntitledDocument() }
        }
        // Surface a non-recursive Copy/Save fallback notice in the document view if direct inline
        // reporting cannot launch the browser; return `false` when the view is gone so ErrorFeedback
        // reopens the original draft in an independent native window instead of dropping it (H6-18, H14-16).
        coordinator.errorRegistry.onFailureHandled = { [weak coordinator] draft in
            guard let view = coordinator?.currentWebView else { return false }
            IncidentNotice.fallback(in: view, draft: draft)
            return true
        }
        coordinator.errorRegistry.onFailure = { [weak coordinator] draft in
            guard let view = coordinator?.currentWebView else { return }
            IncidentNotice.fallback(in: view, draft: draft)
        }
        
        if coordinator.rendererBundleSchemeHandler != nil {
            coordinator.armRendererTimeout()
            let url = RendererBundleSchemeHandler.rendererURL()
            os_log("Loading renderer via custom scheme: %{public}@", log: coordinator.logger, type: .debug, url.absoluteString)
            coordinator.trackRendererNavigation(webView.load(URLRequest(url: url)))
        } else {
            os_log("Failed to find index.html in bundle", log: coordinator.logger, type: .error)
            coordinator.showFailure(.rendererResources, recoveryTitle: "Download Latest Version", recovery: { [weak coordinator] in
                let url = URL(string: "https://github.com/xykong/flux-markdown/releases/latest")!
                if !NSWorkspace.shared.open(url), let view = coordinator?.currentWebView {
                    let incident = coordinator?.errorRegistry.nativeFailure(.browser) ?? ErrorFeedback.capture(.browser, useCachedPreferences: true)
                    IncidentNotice.attachCopyLinkFailure(to: view, incident: incident, text: url.absoluteString)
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
        context.coordinator.attachAppearanceObservation(to: webView)

        context.coordinator.modelIsTruncated = isTruncated
        context.coordinator.onDiskReload = onDiskReload
        context.coordinator.onReadingToolsTrailingInsetChanged = onReadingToolsTrailingInsetChanged
        context.coordinator.usage.attach(webView, document: fileURL)
        context.coordinator.starReminder = starReminder
        starReminder?.attach(webView, url: fileURL, preview: viewMode == .preview)
        context.coordinator.updateContentsSide(webView: webView, side: contentsSide)
        context.coordinator.updateDefaultCopyFormat(webView: webView, format: defaultCopyFormat)
        context.coordinator.updateNativeToolbarWidth(webView: webView, width: nativeToolbarWidth)
        context.coordinator.render(webView: webView, content: content, fileURL: fileURL, viewMode: viewMode, appearanceMode: appearanceMode, baseFontSize: baseFontSize, enableMermaid: enableMermaid, enableKatex: enableKatex, enableEmoji: enableEmoji, enableTypst: enableTypst, codeHighlightTheme: codeHighlightTheme, collapseBlockquotesByDefault: collapseBlockquotesByDefault, showLineNumbers: showLineNumbers, showCopyButtons: showCopyButtons, nativeToolbarWidth: nativeToolbarWidth)
    }

    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        /// Injectable preference store so unit tests never initialize or mutate `AppearancePreference.shared` (B9-06, B15-45).
        var appearancePreferences: AppearancePreference
        var modelIsTruncated = false
        var onDiskReload: ((String, Bool, Data?) -> Void)?
        var onReadingToolsTrailingInsetChanged: ((CGFloat) -> Void)?
        private var lastRenderedTruncated = false
        private var diskIsTruncated: Bool?
        private var lastCommittedTSVCompleteness: CLIErrorGuidance.TSVCompletenessStatus = .complete
        /// Optional test seam overriding native confirmation before exporting a limited/unknown TSV preview (H24-35).
        var tsvPartialExportConfirmationForTesting: ((CLIErrorGuidance.TSVCompletenessStatus, FailureKind) -> Bool)?
        /// Optional test seam overriding "Choose Another File" recovery when read slots are exhausted (H24-30).
        var openAnotherDocumentForTesting: (() -> Void)?
        /// Optional test seam switching the window to Source View from native recovery (H24-30).
        var switchToSourceModeForTesting: (() -> Void)?
        let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "MarkdownWebView")
        let errorRegistry = RendererErrorRegistry()
        private let blockCopyBridge = BlockCopyBridge()
        private let diagramExportBridge = DiagramExportBridge()
        let usage = UsageTelemetrySession(source: "app")
        func showFailure(_ kind: FailureKind, guidance: String? = nil, error: Error? = nil, reason: IncidentReason? = nil, renderingBlocker: FailureKind? = nil, stage: String? = nil, recoveryTitle: String = "Reload", recovery: (() -> Void)? = nil, dismissesOnRecovery: Bool = true, onDismiss: (() -> Void)? = nil, attemptSequence: UInt64 = 0, noticeGroupKey: String? = nil, relabelsAsExportAgainOnSameFileReload: Bool = false) {
            guard let view = currentWebView else { return }
            let incident = errorRegistry.nativeFailure(kind, error: error, reason: reason, renderingBlocker: renderingBlocker, stage: stage)
            IncidentNotice.attach(to: view, incident: incident, guidance: guidance, recoveryTitle: recoveryTitle,
                                  recovery: recovery ?? { [weak self] in self?.retryPreview() },
                                  dismissesOnRecovery: dismissesOnRecovery,
                                  onDismiss: onDismiss,
                                  attemptSequence: attemptSequence,
                                  noticeGroupKey: noticeGroupKey,
                                  relabelsAsExportAgainOnSameFileReload: relabelsAsExportAgainOnSameFileReload)
        }
        private func showOpenFailure(
            _ error: Error,
            for url: URL,
            expectedScope: UUID,
            expectedOrigin: URL,
            clickArrivalSequence: UInt64? = nil,
            requestedTargetURL: URL? = nil,
            canonicalTargetPath: String? = nil,
            onFinished: (() -> Void)? = nil
        ) {
            let effectiveRequestedTarget = requestedTargetURL ?? url
            let present: (ErrorIncident) -> Void = { [weak self] incident in
                defer { onFinished?() }
                guard let self,
                      self.errorRegistry.scope == expectedScope,
                      self.currentFileURL == expectedOrigin,
                      let view = self.currentWebView else { return }
                if let seq = clickArrivalSequence,
                   !self.isLinkClickCurrent(seq, requestedTargetURL: effectiveRequestedTarget, canonicalPath: canonicalTargetPath) {
                    return
                }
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
                      self.currentFileURL == expectedOrigin else {
                    onFinished?()
                    return
                }
                let incident = self.errorRegistry.nativeFailure(kind, error: error, reason: reason)
                present(incident)
            }
        }
        func saveUntitledDocument() {
            if let hook = saveUntitledDocumentForTesting {
                hook()
                return
            }
            if let doc = currentWebView?.window?.windowController?.document as? NSDocument {
                doc.saveAs(nil)
            } else {
                NSDocumentController.shared.currentDocument?.saveAs(nil)
            }
        }

        private func reloadOrRetryCurrentDocument() {
            if let url = currentFileURL {
                reloadFromDisk(url: url, force: true)
            } else {
                retryPreview()
            }
        }

        private func showExportBlockerFailure(
            _ kind: FailureKind,
            blocker: FailureKind,
            imageDetails: ImageBlockerDetails? = nil,
            stage: String? = nil,
            scope: UUID,
            attemptSequence: UInt64 = 0
        ) {
            guard errorRegistry.scope == scope else { return }
            let hasFileURL = (currentFileURL != nil)
            let editOrSaveTitle = hasFileURL ? "Open in External Editor" : "Save As…"
            let editOrSaveAction: () -> Void = { [weak self] in
                guard let self, self.errorRegistry.scope == scope else { return }
                if self.currentFileURL != nil {
                    self.handleOpenInExternalEditor()
                } else {
                    self.saveUntitledDocument()
                }
            }
            switch blocker {
            case .math, .diagram, .mermaid, .vega, .graphviz, .typst:
                showFailure(kind, renderingBlocker: blocker, stage: stage, recoveryTitle: editOrSaveTitle, recovery: editOrSaveAction, attemptSequence: attemptSequence)
            case .images:
                if imageDetails == nil || imageDetails?.canChooseImageFolder == true {
                    showFailure(kind, renderingBlocker: .images, stage: stage ?? "export-image", recoveryTitle: "Choose Image Folder…", recovery: { [weak self] in
                        guard self?.errorRegistry.scope == scope else { return }
                        self?.chooseImageFolder()
                    }, attemptSequence: attemptSequence)
                } else if imageDetails?.category == .remote {
                    showFailure(
                        kind,
                        guidance: "Some remote images could not be loaded for export. Check the image URLs or network connection, then edit the document or try exporting again.",
                        renderingBlocker: .images,
                        stage: "export-image-remote",
                        recoveryTitle: editOrSaveTitle,
                        recovery: editOrSaveAction,
                        attemptSequence: attemptSequence
                    )
                } else if imageDetails?.category == .embedded {
                    showFailure(
                        kind,
                        guidance: "Some embedded images in the document could not be decoded for export. Edit the document to fix or replace them, then try exporting again.",
                        renderingBlocker: .images,
                        stage: "export-image-embedded",
                        recoveryTitle: editOrSaveTitle,
                        recovery: editOrSaveAction,
                        attemptSequence: attemptSequence
                    )
                } else if imageDetails?.category == .mixed {
                    showFailure(
                        kind,
                        guidance: "Some images could not be loaded for export. Review the image sources in the document, then try exporting again.",
                        renderingBlocker: .images,
                        stage: "export-image-mixed",
                        recoveryTitle: editOrSaveTitle,
                        recovery: editOrSaveAction,
                        attemptSequence: attemptSequence
                    )
                } else {
                    showFailure(
                        kind,
                        guidance: "Some local images could not be loaded for export. Check that the referenced files exist and edit the paths if needed, then try exporting again.",
                        renderingBlocker: .images,
                        stage: stage ?? "export-image",
                        recoveryTitle: editOrSaveTitle,
                        recovery: editOrSaveAction,
                        attemptSequence: attemptSequence
                    )
                }
            default:
                let retryTitle = "Export Again"
                showFailure(kind, renderingBlocker: blocker, stage: stage, recoveryTitle: retryTitle, recovery: { [weak self] in
                    guard self?.errorRegistry.scope == scope else { return }
                    if kind == .exportHTML { self?.handleExportHTML() } else { self?.handleExportPDF() }
                }, attemptSequence: attemptSequence)
            }
        }
        private var rendererTimeout: DispatchWorkItem?
        private var rendererNavigationGeneration = 0
        private weak var activeRendererNavigation: WKNavigation?
        private var hasExplicitNavigationObject = false

        func trackRendererNavigation(_ navigation: WKNavigation?) {
            activeRendererNavigation = navigation
            hasExplicitNavigationObject = (navigation != nil)
        }

        private func isCurrentRendererNavigation(_ navigation: WKNavigation?, error: Error) -> Bool {
            RenderExecutionPolicy.shouldHandleNavigationFailure(
                failingNavigationID: navigation.map(ObjectIdentifier.init),
                activeNavigationID: activeRendererNavigation.map(ObjectIdentifier.init),
                hasExplicitNavigationObject: hasExplicitNavigationObject,
                error: error
            )
        }

        func armRendererTimeout() {
            rendererTimeout?.cancel()
            rendererNavigationGeneration += 1
            let capturedGen = rendererNavigationGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isWebViewLoaded, self.rendererNavigationGeneration == capturedGen else { return }
                // Pause usage and star reminder on renderer timeout so blank/failed views never count reading time (H10-08).
                self.starReminder?.pauseForRendererLoss()
                self.usage.pauseForRendererLoss()
                if self.pendingToggleSearchWhileLoading {
                    self.pendingToggleSearchWhileLoading = false
                    self.pendingToggleSearchURL = nil
                    let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                    self.showFailure(.search, error: timeoutErr, recoveryTitle: "Reload Preview", recovery: { [weak self] in
                        self?.retryPreview()
                    }, noticeGroupKey: Self.findNoticeGroupKey)
                }
                self.showFailure(.renderer)
            }
            rendererTimeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
        }
        private func cancelRendererTimeout() {
            rendererTimeout?.cancel()
            rendererTimeout = nil
        }
        var isRendererTimeoutArmedForTesting: Bool {
            rendererTimeout != nil && rendererTimeout?.isCancelled == false
        }
        private var selectedImageFolders: Set<URL> = []

        func chooseImageFolder() {
            let document = currentFileURL
            if let hook = chooseImageFolderForTesting {
                if let folder = hook(document?.deletingLastPathComponent()) {
                    selectedImageFolders.insert(folder)
                    retryPreview()
                }
                return
            }
            guard let window = currentWebView?.window else { return }
            let generation = errorRegistry.scope
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.directoryURL = document?.deletingLastPathComponent()
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let folder = panel.url, let self,
                      self.currentFileURL == document, self.errorRegistry.scope == generation else { return }
                self.selectedImageFolders.insert(folder)
                self.retryPreview()
            }
        }

        private func invalidateInFlightRendererWork(retireStagedScope: Bool = true, invalidateMountedDOM: Bool = false) {
            activeRenderTimeoutWorkItem?.cancel()
            activeRenderTimeoutWorkItem = nil
            activeThemeTimeoutWorkItem?.cancel()
            activeThemeTimeoutWorkItem = nil
            activeHTMLPrepareTimeoutWorkItem?.cancel()
            activeHTMLPrepareTimeoutWorkItem = nil
            activeHTMLPrepareAttemptToken?.cancel()
            activeHTMLPrepareAttemptToken = nil
            currentHTMLPrepareID &+= 1
            _ = renderVersion.next()
            navigationRenderVersion += 1
            requestedNativeGeneration += 1
            themeUpdateSequence &+= 1
            activeRenderAnalysisTask?.cancel()
            activeRenderAnalysisTask = nil
            renderingPositionContent = false
            inFlightThemeTarget = nil
            requestedThemeTarget = nil
            if invalidateMountedDOM {
                // Invalidate mounted DOM identity and active diagram work on actual renderer loss or
                // full WebView reload so stale actions cannot bind to a dead DOM (H22-08).
                isDOMMountedForCurrentURL = false
                committedDOMFileURL = nil
                committedDOMCanonicalPath = nil
                committedDOMGeneration = nil
                pendingReadingJourneyNavigation = nil
                pendingReadingJourneySave = nil
                stagedDOMFileURLByGeneration.removeAll()
                stagedDOMCanonicalPathByGeneration.removeAll()
                diagramExportBridge.cancelAll()
                pendingDeferredPDFExportRequest = nil
            }
            if let inflight = inFlightDiskReload {
                inFlightDiskReload = nil
                for cb in inflight.completions { cb(nil) }
            }
            let abandonedThemeCompletions = pendingThemeReloadCompletions
            pendingThemeReloadCompletions.removeAll()
            for cb in abandonedThemeCompletions { cb(nil) }
            if retireStagedScope {
                errorRegistry.discardAllStagedDocuments()
            }
        }

        func retryPreview() {
            guard let webView = currentWebView else { return }
            isWebViewLoaded = false
            // Pause both star reminder AND usage session immediately on renderer invalidation so
            // failed/stalled reloads never accrue reading seconds without double-counting views (H10-08).
            starReminder?.pauseForRendererLoss()
            usage.pauseForRendererLoss()
            invalidateInFlightRendererWork(retireStagedScope: true, invalidateMountedDOM: true)
            lastRenderedFeatures = nil
            // Select the newest request across BOTH `pendingRenderRequest` and `deferredRenderAfterPDFExport`
            // so a newer disk reload deferred during PDF capture is never overwritten by an older
            // `lastRenderedContent` snapshot stamped with a higher sequence number (H24-06).
            let newestQueued: PendingRenderRequest?
            switch (pendingRenderRequest, deferredRenderAfterPDFExport) {
            case let (p?, d?):
                newestQueued = mergeRenderRequests(p, d)
                pendingRenderRequest = nil
                deferredRenderAfterPDFExport = nil
            case let (p?, nil):
                newestQueued = p
                pendingRenderRequest = nil
            case let (nil, d?):
                newestQueued = d
                deferredRenderAfterPDFExport = nil
            case (nil, nil):
                newestQueued = nil
            }
            if var existing = newestQueued {
                existing.webView = webView
                existing.forceFullRender = true
                if isExportingPDF {
                    deferredRenderAfterPDFExport = existing
                } else {
                    pendingRenderRequest = existing
                }
            } else {
                let retained = lastRenderedContent
                lastRenderedContent = ""
                let fallback = PendingRenderRequest(
                    webView: webView,
                    content: retained,
                    fileURL: currentFileURL,
                    viewMode: lastViewMode,
                    appearanceMode: lastAppearanceMode,
                    baseFontSize: lastBaseFontSize,
                    enableMermaid: lastEnableMermaid,
                    enableKatex: lastEnableKatex,
                    enableEmoji: lastEnableEmoji,
                    enableTypst: lastEnableTypst,
                    codeHighlightTheme: lastCodeHighlightTheme,
                    collapseBlockquotesByDefault: lastCollapseBlockquotesByDefault,
                    showLineNumbers: lastShowLineNumbers,
                    showCopyButtons: lastShowCopyButtons,
                    nativeToolbarWidth: lastNativeToolbarWidth,
                    forceFullRender: true,
                    isDiskReload: false,
                    reloadCompletions: []
                )
                if isExportingPDF {
                    deferRenderDuringPDFExport(fallback)
                } else {
                    enqueuePendingRender(fallback)
                }
            }
            armRendererTimeout()
            trackRendererNavigation(webView.reload())
        }
        private struct PendingRenderRequest {
            weak var webView: WKWebView?
            var content: String
            var fileURL: URL?
            var viewMode: ViewMode
            var appearanceMode: AppearanceMode
            var baseFontSize: Double
            var enableMermaid: Bool
            var enableKatex: Bool
            var enableEmoji: Bool
            var enableTypst: Bool
            var codeHighlightTheme: String
            var collapseBlockquotesByDefault: Bool
            var showLineNumbers: Bool
            var showCopyButtons: Bool
            var nativeToolbarWidth: Int
            var forceFullRender: Bool
            var isDiskReload: Bool
            var readGeneration: Int = 0
            var requestSequence: UInt64 = 0
            var reloadCompletions: [(Bool?) -> Void]
        }
        weak var starReminder: StarReminderSession?
        var isWebViewLoaded = false
        private var nextRenderRequestSequence: UInt64 = 0
        private var pendingRenderRequest: PendingRenderRequest?
        private var deferredRenderAfterPDFExport: PendingRenderRequest?
        /// Tracks an active in-flight disk reload render so switching mode/font on the exact same
        /// content carries forward `isDiskReload`, `readGeneration`, and `reloadCompletions` (H5-04).
        private struct InFlightDiskReloadState {
            let content: String
            let fileURL: URL?
            let readGeneration: Int
            let completions: [(Bool?) -> Void]
            let renderVersion: Int
        }
        private var inFlightDiskReload: InFlightDiskReloadState?
        private var pendingUnverifiedWriteWhileReading = false
        weak var currentWebView: NativeMagnifyingWebView?
        var rendererBundleSchemeHandler: RendererBundleSchemeHandler?
        var currentFileURL: URL? {
            didSet { syncActiveDocumentCanonicalLookupKey() }
        }
        var pendingAnchor: String?

        private func allocateRenderRequestSequence() -> UInt64 {
            nextRenderRequestSequence &+= 1
            return nextRenderRequestSequence
        }

        /// Merges two render requests strictly by monotonic `requestSequence` so an older
        /// PDF-deferred render can NEVER replace a newer queued reload or inherit its callbacks (H22-13).
        private func mergeRenderRequests(_ existing: PendingRenderRequest, _ incoming: PendingRenderRequest) -> PendingRenderRequest {
            let newer: PendingRenderRequest
            let older: PendingRenderRequest
            if incoming.requestSequence >= existing.requestSequence {
                newer = incoming
                older = existing
            } else {
                newer = existing
                older = incoming
            }
            let samePayload = (older.fileURL == newer.fileURL)
                && older.content.utf8.elementsEqual(newer.content.utf8)
                && (!older.isDiskReload || !newer.isDiskReload || older.readGeneration == newer.readGeneration)
            var result = newer
            if samePayload {
                result.forceFullRender = older.forceFullRender || newer.forceFullRender
                result.isDiskReload = older.isDiskReload || newer.isDiskReload
                result.readGeneration = max(older.readGeneration, newer.readGeneration)
                result.reloadCompletions = older.reloadCompletions + newer.reloadCompletions
            } else {
                for cb in older.reloadCompletions { cb(nil) }
            }
            return result
        }

        private func enqueuePendingRender(_ request: PendingRenderRequest) {
            var stamped = request
            if stamped.requestSequence == 0 {
                stamped.requestSequence = allocateRenderRequestSequence()
            }
            if let existing = pendingRenderRequest {
                pendingRenderRequest = mergeRenderRequests(existing, stamped)
            } else {
                pendingRenderRequest = stamped
            }
        }

        private func flushPendingRender() {
            guard let request = pendingRenderRequest else { return }
            pendingRenderRequest = nil
            guard let webView = request.webView ?? currentWebView else {
                for cb in request.reloadCompletions { cb(nil) }
                return
            }
            executeRender(
                webView: webView,
                content: request.content,
                fileURL: request.fileURL,
                viewMode: request.viewMode,
                appearanceMode: request.appearanceMode,
                baseFontSize: request.baseFontSize,
                enableMermaid: request.enableMermaid,
                enableKatex: request.enableKatex,
                enableEmoji: request.enableEmoji,
                enableTypst: request.enableTypst,
                codeHighlightTheme: request.codeHighlightTheme,
                collapseBlockquotesByDefault: request.collapseBlockquotesByDefault,
                showLineNumbers: request.showLineNumbers,
                showCopyButtons: request.showCopyButtons,
                nativeToolbarWidth: request.nativeToolbarWidth,
                forceFullRender: request.forceFullRender,
                isDiskReload: request.isDiskReload,
                readGeneration: request.readGeneration,
                reloadCompletions: request.reloadCompletions
            )
        }

        // File monitoring — delegates directly to the shared HostFileMonitor implementation.
        private let hostFileMonitor = HostFileMonitor()
        private let fileReadVersion = RenderVersionCounter()
        private let exportInvalidationVersion = RenderVersionCounter()
        private var activeReadToken: Int?
        private var isFileReadInFlight: Bool { activeReadToken != nil }
        private var requestedReadGeneration = 0
        private var pendingReloadWhileReading = false
        private var lastObservedDiskRevision: BoundedFileReader.FileRevisionSnapshot?
        private var accessFailureTracker = HostAccessFailureTracker()
        private var isExportingPDF = false
        private var lastKnownFileRevision: BoundedFileReader.FileRevisionSnapshot?
        private var lastFailedFileRevision: BoundedFileReader.FileRevisionSnapshot?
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
        // Latest requested presentation intent tracked independently of last committed render so
        // disk reloads arriving before rendererReady / during PDF export never revert queued modes.
        private var requestedViewMode: ViewMode = .preview
        private var requestedAppearanceMode: AppearanceMode = .light
        private var requestedBaseFontSize: Double = 16
        private var requestedEnableMermaid: Bool = true
        private var requestedEnableKatex: Bool = true
        private var requestedEnableEmoji: Bool = true
        private var requestedEnableTypst: Bool = true
        private var requestedCodeHighlightTheme: String = "default"
        private var requestedCollapseBlockquotesByDefault: Bool = false
        private var requestedShowCopyButtons = true
        private var requestedShowLineNumbers: Bool = false
        private var requestedNativeToolbarWidth: Int = 296
        private var lastContentsSide: ContentsSidebarSide?
        private var lastDefaultCopyFormat: DefaultCopyFormat?
        private var lastNativeToolbarWidth: Int = 296
        private var lastRenderedContent: String = ""
        private var lastRenderedFileURL: URL?
        /// Tracks the last SUCCESSFULLY COMMITTED content keyed by document URL so document switches
        /// and failed intermediate renders never leak an unrelated `prevContent` diff baseline (H9-07).
        private var lastCommittedContentByURL: (url: URL?, content: String)?
        /// Cached canonical path resolved off the main thread so position/reading-journey lookups
        /// never block the UI thread on slow filesystem symlink resolution (H9-14).
        private var currentCanonicalFilePath: String?
        private struct ResolvedThemeTarget: Equatable {
            let mode: AppearanceMode
            let resolvedTheme: String
        }
        /// Tracks acknowledged, requested, and in-flight theme targets separately so rapid reversals
        /// (Light -> Dark -> Light) reconcile to the latest target and stale callbacks are ignored (H8-03).
        private var lastAppliedThemeTarget: ResolvedThemeTarget?
        private var requestedThemeTarget: ResolvedThemeTarget?
        private var inFlightThemeTarget: ResolvedThemeTarget?
        /// Thread-safe concurrency cap for native host I/O workers (image/SVG analysis & disk reads)
        /// so stalled network volumes never spawn unbounded background threads (H18-13).
        private final class BoundedHostIOLimiter {
            private let lock = NSLock()
            private let maxConcurrent: Int
            private var activeCount = 0

            init(maxConcurrent: Int) {
                self.maxConcurrent = max(1, maxConcurrent)
            }

            func tryAcquire() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard activeCount < maxConcurrent else { return false }
                activeCount += 1
                return true
            }

            func release() {
                lock.lock()
                activeCount = max(0, activeCount - 1)
                lock.unlock()
            }

            var activeCountForTesting: Int {
                lock.lock()
                defer { lock.unlock() }
                return activeCount
            }

            var hasAvailableCapacity: Bool {
                lock.lock()
                defer { lock.unlock() }
                return activeCount < maxConcurrent
            }
        }

        private let analysisWorkerLimiter = BoundedHostIOLimiter(maxConcurrent: 2)
        private let diskReadWorkerLimiter = BoundedHostIOLimiter(maxConcurrent: 2)
        /// Bounded coalesced canonical physical path lookup limiter independent of image scanning (H34-07, H-24).
        private let canonicalLookupLimiter = BoundedHostIOLimiter(maxConcurrent: 2)
        private let canonicalLookupStateLock = NSLock()
        private struct CanonicalLookupWaiterEntry {
            let id: UUID
            let slotKey: String?
            let handler: (String) -> Void
            let onCancel: (() -> Void)?
        }
        private struct CanonicalLookupKey: Hashable {
            let path: String
            let identityGeneration: UInt64
        }
        private struct CanonicalLookupFlight {
            let workerToken: UUID
            var waiters: [CanonicalLookupWaiterEntry]
        }
        private struct PendingCanonicalLookupRequest {
            let url: URL
            var resolver: (URL) -> String
            var waiters: [CanonicalLookupWaiterEntry]
        }
        private static let maxPendingCanonicalLookupKeys = 8
        private var inFlightCanonicalLookupsByKey: [CanonicalLookupKey: CanonicalLookupFlight] = [:]
        private var pendingCanonicalLookupQueue: [CanonicalLookupKey: PendingCanonicalLookupRequest] = [:]
        private var pendingCanonicalLookupOrder: [CanonicalLookupKey] = []
        /// Protected canonical lookup key for the currently mounted document so a burst of
        /// unrelated or stale lookups cannot evict the active document from the bounded queue (R48 Host F-03).
        private var activeDocumentCanonicalLookupKey: CanonicalLookupKey?
        internal var tsvCanonicalGraceSecondsForTesting: TimeInterval?

        private func syncActiveDocumentCanonicalLookupKey() {
            let nextKey = currentFileURL.map {
                CanonicalLookupKey(path: $0.standardizedFileURL.path, identityGeneration: documentURLIdentityGeneration)
            }
            canonicalLookupStateLock.lock()
            activeDocumentCanonicalLookupKey = nextKey
            canonicalLookupStateLock.unlock()
        }
        internal var activeCanonicalLookupWorkerCountForTesting: Int { canonicalLookupLimiter.activeCountForTesting }
        internal var retainedCanonicalLookupWaiterCountForTesting: Int {
            canonicalLookupStateLock.lock()
            defer { canonicalLookupStateLock.unlock() }
            let active = inFlightCanonicalLookupsByKey.values.reduce(0) { $0 + $1.waiters.count }
            let pending = pendingCanonicalLookupQueue.values.reduce(0) { $0 + $1.waiters.count }
            return active + pending
        }
        /// Per-coordinator identity used to atomically claim store-backed position/search requests
        /// before evaluating JavaScript so two windows of the same file never both execute them (H34-05).
        private let coordinatorClaimantID = UUID()
        /// H34-08 & H-16: Per-requested-target active link click tracking so a stalled earlier click
        /// never surfaces an open failure after a newer click for the same target succeeded, while
        /// settled targets are pruned as soon as all in-flight attempts for that target finish.
        private struct ActiveLinkClickTrack {
            var latestSequence: UInt64
            var activeCount: Int
        }
        private var latestLinkClickSequenceByTargetPath: [String: ActiveLinkClickTrack] = [:]
        internal var retainedLinkClickTargetCountForTesting: Int {
            latestLinkClickSequenceByTargetPath.count
        }

        private func beginLinkClickSequence(_ seq: UInt64, for requestedTargetURL: URL) {
            let key = requestedTargetURL.standardizedFileURL.path
            var track = latestLinkClickSequenceByTargetPath[key] ?? ActiveLinkClickTrack(latestSequence: seq, activeCount: 0)
            if seq > track.latestSequence {
                track.latestSequence = seq
            }
            track.activeCount += 1
            latestLinkClickSequenceByTargetPath[key] = track
        }

        private func endLinkClickSequence(for requestedTargetURL: URL) {
            let key = requestedTargetURL.standardizedFileURL.path
            guard var track = latestLinkClickSequenceByTargetPath[key] else { return }
            track.activeCount -= 1
            if track.activeCount <= 0 {
                latestLinkClickSequenceByTargetPath.removeValue(forKey: key)
            } else {
                latestLinkClickSequenceByTargetPath[key] = track
            }
        }

        private func isLinkClickCurrent(
            _ seq: UInt64,
            requestedTargetURL: URL,
            canonicalPath: String? = nil
        ) -> Bool {
            let key = requestedTargetURL.standardizedFileURL.path
            if let track = latestLinkClickSequenceByTargetPath[key], seq < track.latestSequence {
                return false
            }
            if !AppDelegate.isRequestedURLArrivalCurrent(seq, for: key) {
                return false
            }
            if let canonicalPath, !AppDelegate.isDocumentOpenArrivalCurrent(seq, forCanonicalPath: canonicalPath) {
                return false
            }
            return true
        }

        /// Coalesces physical canonical path lookups per `(standardizedPath, identityGeneration)` under
        /// `canonicalLookupLimiter` so repeated retries on a stalled volume never accumulate blocked
        /// worker tasks or obsolete waiter closures, a delayed lookup from an invalidated symlink
        /// target can never deliver its stale path to or detach a newer generation's lookup, and
        /// saturated pools queue a bounded retry that executes as soon as a worker finishes
        /// (H34-07, H-24, H-09, R47 Host F-03).
        @discardableResult
        private func requestCoalescedCanonicalPathLookup(
            for url: URL,
            identityGeneration: UInt64,
            slotKey: String? = nil,
            onCancel: (() -> Void)? = nil,
            resolver: @escaping (URL) -> String,
            completion: @escaping (String) -> Void
        ) -> UUID? {
            let key = CanonicalLookupKey(path: url.standardizedFileURL.path, identityGeneration: identityGeneration)
            let waiterID = UUID()
            let entry = CanonicalLookupWaiterEntry(id: waiterID, slotKey: slotKey, handler: completion, onCancel: onCancel)
            var replacedCancellations: [() -> Void] = []
            canonicalLookupStateLock.lock()
            if var flight = inFlightCanonicalLookupsByKey[key] {
                if let slotKey {
                    for existing in flight.waiters where existing.slotKey == slotKey {
                        if let cancel = existing.onCancel { replacedCancellations.append(cancel) }
                    }
                    flight.waiters.removeAll { $0.slotKey == slotKey }
                }
                flight.waiters.append(entry)
                inFlightCanonicalLookupsByKey[key] = flight
                canonicalLookupStateLock.unlock()
                for cancel in replacedCancellations { cancel() }
                return waiterID
            }
            if var pending = pendingCanonicalLookupQueue[key] {
                if let slotKey {
                    for existing in pending.waiters where existing.slotKey == slotKey {
                        if let cancel = existing.onCancel { replacedCancellations.append(cancel) }
                    }
                    pending.waiters.removeAll { $0.slotKey == slotKey }
                }
                pending.resolver = resolver
                pending.waiters.append(entry)
                pendingCanonicalLookupQueue[key] = pending
                canonicalLookupStateLock.unlock()
                for cancel in replacedCancellations { cancel() }
                return waiterID
            }
            if canonicalLookupLimiter.tryAcquire() {
                let workerToken = UUID()
                inFlightCanonicalLookupsByKey[key] = CanonicalLookupFlight(workerToken: workerToken, waiters: [entry])
                canonicalLookupStateLock.unlock()
                launchCanonicalLookupWorker(key: key, url: url, workerToken: workerToken, resolver: resolver)
                return waiterID
            }
            // R47 Host F-03 & R48 Host F-03: Limiter is currently saturated by older storage lookups;
            // queue a bounded pending lookup so the current render binds its canonical path as soon
            // as any worker releases its permit. Never evict the currently mounted document's own
            // canonical lookup in favor of unrelated/stale lookups.
            pendingCanonicalLookupQueue[key] = PendingCanonicalLookupRequest(url: url, resolver: resolver, waiters: [entry])
            pendingCanonicalLookupOrder.append(key)
            while pendingCanonicalLookupOrder.count > Self.maxPendingCanonicalLookupKeys {
                let protectedKey = activeDocumentCanonicalLookupKey
                let evictIndex: Int
                if let staleIdx = pendingCanonicalLookupOrder.firstIndex(where: { candidate in
                    candidate != protectedKey && (protectedKey == nil || candidate.identityGeneration != protectedKey?.identityGeneration)
                }) {
                    evictIndex = staleIdx
                } else if let nonProtectedIdx = pendingCanonicalLookupOrder.firstIndex(where: { $0 != protectedKey }) {
                    evictIndex = nonProtectedIdx
                } else {
                    evictIndex = 0
                }
                let evictedKey = pendingCanonicalLookupOrder.remove(at: evictIndex)
                if let evicted = pendingCanonicalLookupQueue.removeValue(forKey: evictedKey) {
                    for w in evicted.waiters {
                        if let cancel = w.onCancel { replacedCancellations.append(cancel) }
                    }
                }
            }
            canonicalLookupStateLock.unlock()
            for cancel in replacedCancellations { cancel() }
            return waiterID
        }

        private func launchCanonicalLookupWorker(
            key: CanonicalLookupKey,
            url: URL,
            workerToken: UUID,
            resolver: @escaping (URL) -> String
        ) {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                defer {
                    if let self {
                        self.canonicalLookupLimiter.release()
                        self.drainPendingCanonicalLookups()
                    }
                }
                let resolved = resolver(url)
                guard let self else { return }
                self.canonicalLookupStateLock.lock()
                let waiters: [CanonicalLookupWaiterEntry]
                if let current = self.inFlightCanonicalLookupsByKey[key], current.workerToken == workerToken {
                    self.inFlightCanonicalLookupsByKey.removeValue(forKey: key)
                    waiters = current.waiters
                } else {
                    waiters = []
                }
                self.canonicalLookupStateLock.unlock()
                for waiter in waiters {
                    waiter.handler(resolved)
                }
            }
        }

        private func drainPendingCanonicalLookups() {
            while true {
                var nextLaunch: (CanonicalLookupKey, URL, UUID, (URL) -> String)? = nil
                canonicalLookupStateLock.lock()
                while !pendingCanonicalLookupOrder.isEmpty {
                    let candidateKey = pendingCanonicalLookupOrder.removeFirst()
                    guard let req = pendingCanonicalLookupQueue.removeValue(forKey: candidateKey),
                          !req.waiters.isEmpty else {
                        continue
                    }
                    if inFlightCanonicalLookupsByKey[candidateKey] != nil {
                        continue
                    }
                    if canonicalLookupLimiter.tryAcquire() {
                        let workerToken = UUID()
                        inFlightCanonicalLookupsByKey[candidateKey] = CanonicalLookupFlight(workerToken: workerToken, waiters: req.waiters)
                        nextLaunch = (candidateKey, req.url, workerToken, req.resolver)
                    } else {
                        pendingCanonicalLookupOrder.insert(candidateKey, at: 0)
                        pendingCanonicalLookupQueue[candidateKey] = req
                    }
                    break
                }
                canonicalLookupStateLock.unlock()
                guard let (key, url, workerToken, resolver) = nextLaunch else { return }
                launchCanonicalLookupWorker(key: key, url: url, workerToken: workerToken, resolver: resolver)
            }
        }

        private func hasInFlightCanonicalLookup(for url: URL, identityGeneration: UInt64) -> Bool {
            let key = CanonicalLookupKey(path: url.standardizedFileURL.path, identityGeneration: identityGeneration)
            canonicalLookupStateLock.lock()
            defer { canonicalLookupStateLock.unlock() }
            if let flight = inFlightCanonicalLookupsByKey[key], !flight.waiters.isEmpty {
                return true
            }
            if let pending = pendingCanonicalLookupQueue[key], !pending.waiters.isEmpty {
                return true
            }
            return false
        }

        private func cancelCanonicalLookupWaiter(_ waiterID: UUID, for url: URL, identityGeneration: UInt64) {
            let key = CanonicalLookupKey(path: url.standardizedFileURL.path, identityGeneration: identityGeneration)
            canonicalLookupStateLock.lock()
            if var flight = inFlightCanonicalLookupsByKey[key] {
                flight.waiters.removeAll { $0.id == waiterID }
                inFlightCanonicalLookupsByKey[key] = flight
            }
            if var pending = pendingCanonicalLookupQueue[key] {
                pending.waiters.removeAll { $0.id == waiterID }
                if pending.waiters.isEmpty {
                    pendingCanonicalLookupQueue.removeValue(forKey: key)
                    pendingCanonicalLookupOrder.removeAll { $0 == key }
                } else {
                    pendingCanonicalLookupQueue[key] = pending
                }
            }
            canonicalLookupStateLock.unlock()
        }

        private func clearAllCanonicalLookupWaiters() {
            var cancellations: [() -> Void] = []
            canonicalLookupStateLock.lock()
            // H-09 & R47 Host F-03: Detach every old in-flight and queued entry completely so a
            // newly started identity generation never joins an obsolete lookup or receives a stale path.
            let oldFlights = inFlightCanonicalLookupsByKey
            let oldPending = pendingCanonicalLookupQueue
            inFlightCanonicalLookupsByKey.removeAll()
            pendingCanonicalLookupQueue.removeAll()
            pendingCanonicalLookupOrder.removeAll()
            canonicalLookupStateLock.unlock()
            for flight in oldFlights.values {
                for entry in flight.waiters {
                    if let cancel = entry.onCancel { cancellations.append(cancel) }
                }
            }
            for pending in oldPending.values {
                for entry in pending.waiters {
                    if let cancel = entry.onCancel { cancellations.append(cancel) }
                }
            }
            for cancel in cancellations { cancel() }
        }
        private var activeDiskReadTimeoutWorkItem: DispatchWorkItem?
        /// Test hook intercepting native image/SVG analysis & canonical path resolution before JS render (H18-13).
        var renderAnalysisProviderForTesting: ((URL, String, [URL], @escaping () -> Bool) -> MarkdownImageDataCollector.AnalysisResult?)?
        var canonicalPathResolverForTesting: ((URL) -> String)?
        /// Test hook overriding the native deadline for disk reloads (H18-13).
        var diskReadTimeoutForTesting: TimeInterval?
        /// Test hook intercepting native disk reads during `reloadFromDisk` (H18-13).
        var fileReadProviderForTesting: ((URL) throws -> (String, BoundedFileReader.FileRevisionSnapshot?, Bool, Bool, Data?))?
        internal var activeAnalysisWorkerCountForTesting: Int { analysisWorkerLimiter.activeCountForTesting }
        internal var activeDiskReadWorkerCountForTesting: Int { diskReadWorkerLimiter.activeCountForTesting }

        /// True whenever a fast-path theme update failed or timed out without committing, keeping
        /// HTML/PDF export blocked until a subsequent full render or theme update succeeds (H13-07).
        private var themeSyncFailed = false
        private var hasInFlightThemeUpdate: Bool {
            inFlightThemeTarget != nil
                || (requestedThemeTarget != nil && requestedThemeTarget != lastAppliedThemeTarget)
        }
        private var hasPendingThemeUpdate: Bool {
            themeSyncFailed || hasInFlightThemeUpdate
        }
        internal var isThemeSyncFailedForTesting: Bool { themeSyncFailed && !hasInFlightThemeUpdate }
        /// Tracks the document URL that actually owns the currently mounted DOM so clicks arriving
        /// during an A -> B rebind gap (before B's DOM commits) never resolve against B's folder (H13-05).
        private var committedDOMFileURL: URL?
        private var committedDOMCanonicalPath: String?
        internal var committedDOMCanonicalPathForTesting: String? { committedDOMCanonicalPath }
        internal func setCurrentCanonicalPathForTesting(_ path: String?) { currentCanonicalFilePath = path }
        internal func clearCommittedCanonicalPathForTesting() { committedDOMCanonicalPath = nil }
        /// Buffers reading-journey `"navigate"` / `"save"` actions received while the mounted DOM's
        /// canonical path is still resolving asynchronously, replaying them once bound (R41 F-09).
        private var pendingReadingJourneyNavigation: (body: [String: Any], generation: String, url: URL)?
        private var pendingReadingJourneySave: (body: [String: Any], generation: String, url: URL)?
        private var inFlightLateCanonicalBind: (generation: String, canonicalPath: String)?
        internal var lastLateReadingIdentityBindResultForTesting: (generation: String, bound: Bool)?
        private var committedDOMGeneration: String?
        private var isDOMMountedForCurrentURL = false
        private var stagedDOMFileURLByGeneration: [String: URL?] = [:]
        private var stagedDOMCanonicalPathByGeneration: [String: String] = [:]
        /// Test hook intercepting PDF recovery reopen attempts via DocumentOpenSupport (H13-23).
        static var pdfDocumentOpenerForTesting: ((URL, @escaping (Error?) -> Void) -> Void)?
        private var themeUpdateSequence: UInt64 = 0
        private var pendingThemeReloadCompletions: [(Bool?) -> Void] = []
        private var activeThemeTimeoutWorkItem: DispatchWorkItem?
        /// Test hook intercepting fast-path `window.updateTheme(...)` evaluation (H8-03).
        var themeJavaScriptEvaluatorForTesting: ((String, @escaping (Any?, Error?) -> Void) -> Void)?
        /// Test hook overriding the native deadline for fast-path theme updates (H12-07).
        var themeTimeoutForTesting: TimeInterval?
        /// Test hook intercepting full-render JS evaluation (`window.renderMarkdown` / `window.renderSource`) (B10-38).
        var renderJavaScriptEvaluatorForTesting: ((String, @escaping (Result<Any, Error>) -> Void) -> Void)?
        /// R59 H-F04: Optional test seam observing the exact structured `callAsyncJavaScript` template
        /// and arguments dictionary (and whether `prepareRenderContent` ran off MainActor).
        var renderStructuredCallForTesting: ((String, [String: Any], @escaping (Result<Any, Error>) -> Void) -> Void)?
        var onPrepareRenderContentThreadForTesting: ((Bool) -> Void)?
        private var activeRenderAnalysisTask: Task<Void, Never>?
        private var activeRenderTimeoutWorkItem: DispatchWorkItem?
        private var activeOverlayWaitSearchID: UUID?
        private var activeOverlayWaitAttemptToken: UInt64 = 0
        private var activeOverlayWaitScope: UUID?
        private var activeOverlayWaitFileURL: URL?
        private var activeOverlayWaitCanonicalPath: String?
        private var latestSearchAttemptID: UUID?
        private var latestPositionNavigationSequence: UInt64 = 0
        /// H33-09: One-shot retry target preserved across renderer reconstruction when a user
        /// retries a timed-out position jump after WebContent termination.
        private var pendingRetryPositionAfterReload: (fileURL: URL, sequence: UInt64, position: DocumentPosition)?
        /// Thread-safe per-attempt cancellation token for HTML export preparation and assembly (H19-15, H33-12).
        /// Supports immediate payload release hooks when cancelled, timed out, or superseded.
        final class ExportAttemptCancellationToken: @unchecked Sendable {
            private let lock = NSLock()
            private var cancelled = false
            private var onCancelHandlers: [() -> Void] = []

            var isCancelled: Bool {
                lock.lock()
                defer { lock.unlock() }
                return cancelled
            }

            func onCancel(_ handler: @escaping () -> Void) {
                lock.lock()
                if cancelled {
                    lock.unlock()
                    handler()
                    return
                }
                onCancelHandlers.append(handler)
                lock.unlock()
            }

            func cancel() {
                lock.lock()
                guard !cancelled else {
                    lock.unlock()
                    return
                }
                cancelled = true
                let handlers = onCancelHandlers
                onCancelHandlers.removeAll()
                lock.unlock()
                for h in handlers { h() }
            }
        }

        /// H33-12: Bounded process-wide HTML export assembly coordinator. Limits concurrent workers
        /// to 2, allows at most 1 replaceable pending request per window (and a bounded process-wide
        /// pending cap), immediately releases payloads on cancellation/supersession, and refuses new
        /// captures before WebKit serialization when all workers are stuck in blocked reads.
        final class BoundedHTMLAssemblyCoordinator: @unchecked Sendable {
            static let shared = BoundedHTMLAssemblyCoordinator()

            final class PayloadBox: @unchecked Sendable {
                private let lock = NSLock()
                private var package: HTMLExportPackage?
                private var snapshot: LocalSchemeHandler.AuthorizedResourcesSnapshot?

                init(package: HTMLExportPackage, snapshot: LocalSchemeHandler.AuthorizedResourcesSnapshot) {
                    self.package = package
                    self.snapshot = snapshot
                }

                func take() -> (HTMLExportPackage, LocalSchemeHandler.AuthorizedResourcesSnapshot)? {
                    lock.lock()
                    defer { lock.unlock() }
                    guard let p = package, let s = snapshot else { return nil }
                    package = nil
                    snapshot = nil
                    return (p, s)
                }

                func release() {
                    lock.lock()
                    package = nil
                    snapshot = nil
                    lock.unlock()
                }

                var hasPayloadForTesting: Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    return package != nil || snapshot != nil
                }
            }

            private struct PendingWork {
                let windowKey: ObjectIdentifier
                let token: ExportAttemptCancellationToken
                let box: PayloadBox
                let run: () -> Void
                let onCancel: () -> Void
            }

            private let lock = NSLock()
            private let workerQueue = DispatchQueue(
                label: "com.xykong.Markdown.HTMLExportAssembly",
                qos: .userInitiated,
                attributes: .concurrent
            )
            private let maxActiveWorkers = 2
            private var maxGlobalPending = 2
            private var activeTokens: [UUID: ExportAttemptCancellationToken] = [:]
            private var pendingOrder: [ObjectIdentifier] = []
            private var pendingByWindow: [ObjectIdentifier: PendingWork] = [:]

            var activeWorkerCountForTesting: Int {
                lock.lock(); defer { lock.unlock() }
                return activeTokens.count
            }

            var pendingRequestCountForTesting: Int {
                lock.lock(); defer { lock.unlock() }
                return pendingByWindow.count
            }

            func resetLimitsForTesting(maxGlobalPending: Int = 2) {
                lock.lock()
                self.maxGlobalPending = max(0, maxGlobalPending)
                lock.unlock()
            }

            /// Checks admission BEFORE capturing another HTML package from WebKit.
            func canAdmitCapture(for windowKey: ObjectIdentifier) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if activeTokens.count < maxActiveWorkers {
                    return true
                }
                let stalledCount = activeTokens.values.filter { $0.isCancelled }.count
                if stalledCount >= maxActiveWorkers {
                    return false
                }
                if pendingByWindow[windowKey] != nil {
                    return true
                }
                return pendingByWindow.count < maxGlobalPending
            }

            func enqueueOrRun(
                windowKey: ObjectIdentifier,
                token: ExportAttemptCancellationToken,
                box: PayloadBox,
                work: @escaping () -> Void,
                onCancelledOrBusy: @escaping (_ busy: Bool) -> Void
            ) {
                token.onCancel { [weak self, box] in
                    box.release()
                    self?.dropCancelledPending(windowKey: windowKey, token: token)
                }
                lock.lock()
                if token.isCancelled {
                    lock.unlock()
                    box.release()
                    onCancelledOrBusy(false)
                    return
                }
                if activeTokens.count < maxActiveWorkers {
                    let workerID = UUID()
                    activeTokens[workerID] = token
                    lock.unlock()
                    dispatchOnWorker(workerID: workerID, work: work)
                    return
                }
                let stalledCount = activeTokens.values.filter { $0.isCancelled }.count
                if stalledCount >= maxActiveWorkers {
                    lock.unlock()
                    box.release()
                    onCancelledOrBusy(true)
                    return
                }
                let replaced = pendingByWindow[windowKey]
                if replaced == nil && pendingByWindow.count >= maxGlobalPending {
                    lock.unlock()
                    box.release()
                    onCancelledOrBusy(true)
                    return
                }
                pendingByWindow[windowKey] = PendingWork(
                    windowKey: windowKey,
                    token: token,
                    box: box,
                    run: work,
                    onCancel: { onCancelledOrBusy(false) }
                )
                pendingOrder.removeAll { $0 == windowKey }
                pendingOrder.append(windowKey)
                lock.unlock()
                if let replaced {
                    replaced.box.release()
                    replaced.token.cancel()
                    replaced.onCancel()
                }
            }

            private func dropCancelledPending(windowKey: ObjectIdentifier, token: ExportAttemptCancellationToken) {
                lock.lock()
                guard let current = pendingByWindow[windowKey], current.token === token else {
                    lock.unlock()
                    return
                }
                pendingByWindow.removeValue(forKey: windowKey)
                pendingOrder.removeAll { $0 == windowKey }
                lock.unlock()
                current.box.release()
                current.onCancel()
            }

            private func dispatchOnWorker(workerID: UUID, work: @escaping () -> Void) {
                workerQueue.async { [weak self] in
                    work()
                    self?.workerFinished(workerID: workerID)
                }
            }

            private func workerFinished(workerID: UUID) {
                var nextToRun: (UUID, () -> Void)? = nil
                var skippedCancelled: [PendingWork] = []
                lock.lock()
                activeTokens.removeValue(forKey: workerID)
                while activeTokens.count < maxActiveWorkers, !pendingOrder.isEmpty {
                    let key = pendingOrder.removeFirst()
                    guard let entry = pendingByWindow.removeValue(forKey: key) else { continue }
                    if entry.token.isCancelled {
                        skippedCancelled.append(entry)
                        continue
                    }
                    let nextID = UUID()
                    activeTokens[nextID] = entry.token
                    nextToRun = (nextID, entry.run)
                    break
                }
                lock.unlock()
                for dropped in skippedCancelled {
                    dropped.box.release()
                    dropped.onCancel()
                }
                if let (nextID, run) = nextToRun {
                    dispatchOnWorker(workerID: nextID, work: run)
                }
            }
        }

        var htmlPackageScriptRunnerForTesting: ((@escaping (Result<Any, Error>) -> Void) -> Void)?
        var htmlResourceReaderForTesting: ((AuthorizedLocalResource, Int, (() -> Bool)?) throws -> Data)?

        private var currentHTMLPrepareID: UInt64 = 0
        private var activeHTMLPrepareTimeoutWorkItem: DispatchWorkItem?
        private var activeHTMLPrepareAttemptToken: ExportAttemptCancellationToken?
        private var canonicalLookupGeneration: UInt64 = 0
        private let positionResolutionIOQueue = DispatchQueue(label: "com.xykong.Markdown.PositionResolveIO", qos: .userInitiated)

        /// Tracks a pending search handoff from initial document binding through completion so closing
        /// before the first render finishes still discards the stale request (H9-05).
        private var trackedPendingSearchID: UUID?
        private var trackedPendingSearchURL: URL?
        private var trackedPendingSearchCanonicalPath: String?
        /// Tracks a pending line/anchor position handoff alongside search so closing or switching
        /// before first render discards ONLY that UUID instead of letting it leak onto a later open (H10-06).
        private var trackedPendingPositionID: UUID?
        private var trackedPendingPositionURL: URL?
        private var trackedPendingPositionCanonicalPath: String?
        /// Unique owner ID for the currently active WebView PDF capture so a delayed completion of
        /// an earlier destination commit can NEVER clear a newer export's cancellation handle or
        /// flush its deferred renders (H15-03).
        private var activePDFCaptureAttemptID: UUID?
        private enum PDFCancelReason {
            case teardown
            case documentSwitch
            case webContentTermination
        }
        /// Cancels/settles an in-flight PDF `prepareExport` on teardown, document URL change,
        /// or WebContent process termination (H10-14, R51 Host F-02).
        private var activePDFPrepareCancel: (id: UUID, cancel: (PDFCancelReason) -> Void)?
        /// Cancels/settles an in-flight pre-commit PDF preflight/print on teardown, switch,
        /// WebContent process termination, or timeout (H12-05, H15-03, R51 Host F-02).
        private var activePDFPrintCancel: (id: UUID, cancel: (PDFCancelReason) -> Void)?
        private var nextExportAttemptSequence: UInt64 = 0
        private struct PDFPanelOriginSnapshot {
            weak var webView: WKWebView?
            let fileURL: URL?
            let scope: UUID
            let nativeGen: Int
            let readGen: Int
            let themeSeq: UInt64
            let attemptSequence: UInt64
        }
        /// R43 Host F-09: Configurable timeout bounding uncached origin canonical path lookup
        /// when clicking an absolute Markdown link so a stalled origin volume never blocks opening
        /// an already-resolved healthy target.
        var linkOriginCanonicalTimeoutForTesting: TimeInterval?
        /// R43 Host F-01 / F-08: Optional test providers for preserved displaced-file recovery.
        static var preservedConflictDestinationProviderForTesting: (() -> URL?)?
        static var preservedConflictRevealHandlerForTesting: ((URL) -> Void)?
        private static let preservedConflictNoticeGroupPrefix = "preserved-conflict-"

        private static func captureConsistentExportPreferences() -> (settings: [String: Any], uiLanguage: String) {
            let pref = ErrorFeedback.preferenceProvider()
            let settings = pref.cachedDiagnosticSettings
            let lang = (settings["uiLanguage"] as? String) ?? pref.cachedUILanguage
            return (settings, lang)
        }

        private struct PendingHTMLSavePresentation {
            let htmlString: String
            let exportScope: UUID
            let exportFileURL: URL?
            let exportNativeGen: Int
            let exportReadGen: Int
            let exportThemeSeq: UInt64
            let attemptSequence: UInt64
            let frozenSettings: [String: Any]
            let frozenUILanguage: String
            weak var webView: WKWebView?
            weak var window: NSWindow?
            let defaultFilename: String
        }
        private var pendingHTMLSavePresentation: PendingHTMLSavePresentation?
        private var htmlVisibilityObservers: [NSObjectProtocol] = []
        /// Test hooks for deterministic HTML/PDF/Help/Render/Navigation verification (H8-05..H12-19).
        var htmlFileWriterForTesting: ((String, URL, @escaping (Result<Void, Error>) -> Void) -> Void)?
        var htmlSavePanelProviderForTesting: ((String, @escaping (URL?) -> Void) -> Void)?
        var htmlExportProviderForTesting: ((@escaping (Result<String, RendererExportFailure>) -> Void) -> Void)?
        var htmlPrepareTimeoutForTesting: TimeInterval?
        var helpJavaScriptEvaluatorForTesting: ((String, @escaping (Any?, Error?) -> Void) -> Void)?
        var pdfSavePanelProviderForTesting: ((String, Double, @escaping (URL?, Double) -> Void) -> Void)?
        var pdfPrepareEvaluatorForTesting: ((@escaping (Result<Any, Error>) -> Void) -> Void)?
        var pdfPrepareTimeoutForTesting: TimeInterval?
        var pdfPrintTimeoutForTesting: TimeInterval?
        var pdfPrintOperationRunnerForTesting: ((URL, DestinationPublicationQueue.Ticket, @escaping (Bool) -> Void) -> Void)?
        /// Extended test runner exposing `onPrintCaptureCompleted` so tests can overlap export B
        /// with export A's post-capture destination commit (H15-03).
        var pdfPrintOperationRunnerWithCaptureHookForTesting: ((URL, DestinationPublicationQueue.Ticket, @escaping () -> Void, @escaping (Bool) -> Void) -> Void)?
        var renderTimeoutForTesting: TimeInterval?
        var positionNavigatorForTesting: ((DocumentPosition, @escaping (Result<Any, Error>) -> Void) -> Void)?
        var tsvReaderForTesting: ((URL, ((PreviewFileRevision) -> Void)?) throws -> (snapshot: PreviewFileReader.Snapshot, fileRevision: BoundedFileReader.FileRevisionSnapshot, changedDuringRead: Bool))?
        var pdfReopenDocumentForTesting: ((URL) -> Void)?
        var searchExplicitlyOpenedHookForTesting: (() -> Void)?
        var positionNavigationTimeoutForTesting: TimeInterval?
        var searchEvaluationTimeoutForTesting: TimeInterval?
        var searchOverlayWaitTimeoutForTesting: TimeInterval?
        var externalEditorRunnerForTesting: ((URL, @escaping (Int32, Error?) -> Void) -> (() -> Void)?)?
        var externalEditorTimeoutForTesting: TimeInterval?
        var saveUntitledDocumentForTesting: (() -> Void)?
        var chooseImageFolderForTesting: ((URL?) -> URL?)?
        var commandTargetResolverForTesting: (() -> NSWindow?)?
        private var externalEditorAttemptSequence: UInt64 = 0
        private var activeExternalEditorCancel: (() -> Void)?
        private var pendingDeferredPDFExportRequest: (fileURL: URL?, scope: UUID, requireKeyWindow: Bool)?
        internal var hasPendingDeferredPDFExportForTesting: Bool { pendingDeferredPDFExportRequest != nil }
        internal var hasPendingHTMLSavePresentationForTesting: Bool { pendingHTMLSavePresentation != nil }
        internal var htmlVisibilityObserverCountForTesting: Int { htmlVisibilityObservers.count }
        internal var isRenderingPositionContentForTesting: Bool { renderingPositionContent }
        internal var isExportingPDFForTesting: Bool { isExportingPDF }
        internal var hasActivePDFPrepareCancelForTesting: Bool { activePDFPrepareCancel != nil }
        internal var hasActivePDFPrintCancelForTesting: Bool { activePDFPrintCancel != nil }
        internal var hasDeferredRenderAfterPDFExportForTesting: Bool { deferredRenderAfterPDFExport != nil }
        internal var isRendererReadyForTesting: Bool { isWebViewLoaded }
        internal var isDOMMountedForCurrentURLForTesting: Bool { isDOMMountedForCurrentURL }
        internal var committedDOMGenerationForTesting: String? { committedDOMGeneration }
        internal var canExportCommittedRenderForTesting: Bool {
            isDOMMountedForCurrentURL && committedDOMGeneration != nil && RenderExecutionPolicy.canExportCommittedRender(
                isWebViewLoaded: isWebViewLoaded,
                renderingPositionContent: renderingPositionContent,
                hasPendingRenderRequest: pendingRenderRequest != nil,
                requestedNativeGeneration: requestedNativeGeneration,
                lastCommittedNativeGeneration: lastCommittedNativeGeneration,
                isFileReadInFlight: isFileReadInFlight,
                hasPendingReloadWhileReading: pendingReloadWhileReading,
                hasDeferredRenderAfterPDFExport: deferredRenderAfterPDFExport != nil,
                hasPendingThemeUpdate: hasPendingThemeUpdate
            )
        }
        internal func setCanonicalFilePathForTesting(_ path: String?) {
            currentCanonicalFilePath = path
        }
        internal var currentCanonicalFilePathForTesting: String? { currentCanonicalFilePath }
        internal func bindForTesting(webView: NativeMagnifyingWebView, fileURL: URL?, rendererReady: Bool = true) {
            if currentFileURL != fileURL {
                documentURLIdentityGeneration &+= 1
            }
            currentWebView = webView
            currentFileURL = fileURL
            committedDOMFileURL = rendererReady ? fileURL : nil
            committedDOMCanonicalPath = rendererReady ? currentCanonicalFilePath : nil
            committedDOMGeneration = rendererReady ? errorRegistry.scope.uuidString : nil
            isDOMMountedForCurrentURL = rendererReady
            isWebViewLoaded = rendererReady
            if rendererReady {
                requestedNativeGeneration = max(1, requestedNativeGeneration)
                lastCommittedNativeGeneration = requestedNativeGeneration
            }
        }
        internal func triggerRenderForTesting(content: String, in webView: NativeMagnifyingWebView, fileURL: URL?, isDiskReload: Bool = false, readGeneration: Int = 0, completion: ((Bool?) -> Void)? = nil) {
            let req = PendingRenderRequest(
                webView: webView,
                content: content,
                fileURL: fileURL,
                viewMode: .preview,
                appearanceMode: .light,
                baseFontSize: 16,
                enableMermaid: false,
                enableKatex: false,
                enableEmoji: false,
                enableTypst: false,
                codeHighlightTheme: "default",
                collapseBlockquotesByDefault: false,
                showLineNumbers: false,
                showCopyButtons: true,
                nativeToolbarWidth: 296,
                forceFullRender: true,
                isDiskReload: isDiskReload,
                readGeneration: readGeneration,
                reloadCompletions: completion.map { [$0] } ?? []
            )
            enqueuePendingRender(req)
            if isWebViewLoaded {
                flushPendingRender()
            }
        }
        internal func simulateRendererReadyForTesting() {
            isWebViewLoaded = true
            flushPendingRender()
            if pendingRenderRequest == nil, let webView = currentWebView {
                flushPendingToggleSearchIfReady(in: webView)
            }
        }
        private let pollingInterval: TimeInterval = 2.0
        internal var pollingIntervalForTesting: TimeInterval?
        private var hasAppliedInitialZoomReset: Bool = false
        /// R62 H-F04: Tracks whether the window's initial zoom came from an unresolved local
        /// preference default so hydrating the real global zoom updates an untouched window once
        /// without overriding user zoom or per-document reading snapshots.
        private var appliedProvisionalInitialZoom: Bool = false
        private var provisionalInitialZoomUserRevision: UInt64 = 0
        internal var bindReadingIdentityResultProviderForTesting: ((String, String, [String: Any]?) -> [String: Any]?)?
        internal var deferredColdRestoreResultProviderForTesting: (([String: Any]) -> [String: Any]?)?
        private let renderVersion = RenderVersionCounter()
        private var navigationRenderVersion = 0
        private var requestedNativeGeneration = 0
        private var lastCommittedNativeGeneration = 0
        private var renderingPositionContent = false

        /// Resolves whether a broadcast or targeted document command belongs to THIS coordinator's
        /// window. Never matches two views of the same document or `nil === nil` (H22-11).
        private func matchesCommandTarget(_ notification: Notification?) -> Bool {
            guard let window = currentWebView?.window else { return false }
            if let explicitTarget = notification?.object as? NSWindow {
                return window === explicitTarget
            }
            if let resolver = commandTargetResolverForTesting {
                return resolver() === window
            }
            if let resolved = DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() {
                return resolved === window
            }
            if window.isKeyWindow {
                return true
            }
            if let currentDoc = NSDocumentController.shared.currentDocument,
               let doc = window.windowController?.document as? NSDocument,
               doc === currentDoc {
                return currentDoc.windowControllers.first?.window === window
            }
            return false
        }

        init(appearancePreferences: AppearancePreference? = nil) {
            self.appearancePreferences = appearancePreferences ?? ErrorFeedback.preferenceProvider()
            super.init()
            NotificationCenter.default.addObserver(self,selector:#selector(readingBack(_:)),name:Notification.Name("FluxMarkdown.readingBack"),object:nil)
            NotificationCenter.default.addObserver(self,selector:#selector(readingForward(_:)),name:Notification.Name("FluxMarkdown.readingForward"),object:nil)
            NotificationCenter.default.addObserver(self,selector:#selector(updateReadingJourney),name:ReadingJourneyStore.changed,object:nil)
            NotificationCenter.default.addObserver(self,selector:#selector(restoreReadingJourney),name:ReadingJourneyStore.restore,object:nil)
            NotificationCenter.default.addObserver(self, selector: #selector(handlePositionRequest),
                                                   name: DocumentPositionStore.notification, object: nil)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleToggleSearchNotification(_:)),
                name: .toggleSearch,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleExportHTMLNotification(_:)),
                name: .exportHTML,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleExportPDFNotification(_:)),
                name: .exportPDF,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleToggleHelpNotification(_:)),
                name: .toggleHelp,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleZoomInNotification(_:)),
                name: .zoomIn,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleZoomOutNotification(_:)),
                name: .zoomOut,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleResetZoomNotification(_:)),
                name: .resetZoom,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleReloadFileNotification(_:)),
                name: .reloadFile,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleOpenInExternalEditorNotification(_:)),
                name: .openInExternalEditor,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleLocalPreferencesHydrated(_:)),
                name: AppearancePreference.localPreferencesHydratedNotification,
                object: nil
            )
        }

        @objc private func handleLocalPreferencesHydrated(_ notification: Notification) {
            if let sender = notification.object as? AppearancePreference, sender !== appearancePreferences {
                return
            }
            guard appliedProvisionalInitialZoom,
                  appearancePreferences.hasHydratedLocalZoomLevel,
                  let webView = currentWebView as? NativeMagnifyingWebView else {
                return
            }
            guard webView.userZoomRevision == provisionalInitialZoomUserRevision else {
                appliedProvisionalInitialZoom = false
                return
            }
            let activeGen = committedDOMGeneration
            let hasAppliedSnapshot = (activeGen != nil && appliedReadingSnapshotGeneration == activeGen)
            let canonicalPath = committedDOMCanonicalPath ?? currentCanonicalFilePath
            let hasDocumentSnapshot = hasAppliedSnapshot
                || (canonicalPath.flatMap { ReadingJourneyStore.shared.state(canonicalPath: $0) } != nil)
            guard !hasDocumentSnapshot else {
                appliedProvisionalInitialZoom = false
                return
            }
            appliedProvisionalInitialZoom = false
            let hydratedZoom = NativeMagnifyingWebView.initialReadingZoom(from: appearancePreferences)
            webView.applyHydratedGlobalZoom(hydratedZoom)
        }

        internal func applyInitialZoomAtRendererReady(in webView: NativeMagnifyingWebView) {
            // Never resolve symlinks synchronously on the main thread when the background
            // worker has not resolved `currentCanonicalFilePath` yet; the first render
            // adopts the worker-resolved snapshot zoom right on commit (H10-07).
            let savedSnapshot = currentCanonicalFilePath.flatMap { ReadingJourneyStore.shared.state(canonicalPath: $0) }
            if !hasAppliedInitialZoomReset {
                hasAppliedInitialZoomReset = true
                let initial = NativeMagnifyingWebView.initialReadingZoom(from: appearancePreferences)
                if let savedSnapshot {
                    appliedProvisionalInitialZoom = false
                    // Adopt the saved reading snapshot's zoom so PDF export defaults match visual zoom (H9-08).
                    webView.adoptReadingZoom(CGFloat(savedSnapshot.zoom))
                } else {
                    let wasHydrated = appearancePreferences.hasHydratedLocalZoomLevel
                    webView.readingZoom = initial
                    appliedProvisionalInitialZoom = !wasHydrated
                    provisionalInitialZoomUserRevision = webView.userZoomRevision
                }
                os_log("🔵 Initial readingZoom restored to %.2f at rendererReady", log: logger, type: .debug, webView.readingZoom)
            } else if let savedSnapshot {
                appliedProvisionalInitialZoom = false
                webView.adoptReadingZoom(CGFloat(savedSnapshot.zoom))
            } else {
                // Re-sync current window zoom into freshly reloaded JS runtime after retryPreview / reload (H5-02).
                let currentZoom = webView.readingZoom
                webView.readingZoom = currentZoom
                os_log("🔵 Re-synced window readingZoom %.2f at rendererReady", log: logger, type: .debug, currentZoom)
            }
        }
        
        /// R44 Host F-07: Pending PDF/HTML preserved-conflict recoveries owned independently of
        /// transient document notices so URL changes, teardown, or notice eviction never strand
        /// hidden displaced files.
        struct PendingExportPreservedConflict: Identifiable {
            let id: UUID
            let kind: FailureKind
            let originFileURL: URL?
            let attemptSequence: UInt64
            let incident: ErrorIncident
            let preservedURL: URL
            let isHidden: Bool
            let guidance: String
            let recoveryTitle: String
            let recoveryAction: () -> Void
            let secondaryRecoveryTitle: String?
            let secondaryRecoveryAction: (() -> Void)?
        }

        private var pendingPreservedConflicts: [PendingExportPreservedConflict] = []
        /// Detached application-level recovery store surviving coordinator URL transitions and teardown (R44 Host F-07).
        @MainActor
        static var detachedPreservedConflicts: [PendingExportPreservedConflict] = []
        @MainActor
        static var detachedPreservedConflictPresenterForTesting: ((PendingExportPreservedConflict) -> Void)?

        @MainActor
        static func resetDetachedPreservedConflictsForTesting() {
            detachedPreservedConflicts.removeAll()
            detachedPreservedConflictPresenterForTesting = nil
        }

        internal var pendingPreservedConflictsForTesting: [PendingExportPreservedConflict] {
            pendingPreservedConflicts
        }

        @MainActor
        private func registerPendingPreservedConflict(_ record: PendingExportPreservedConflict) {
            pendingPreservedConflicts.removeAll { $0.id == record.id }
            pendingPreservedConflicts.append(record)
        }

        @MainActor
        private func resolvePendingPreservedConflict(id: UUID) {
            pendingPreservedConflicts.removeAll { $0.id == id }
            Self.detachedPreservedConflicts.removeAll { $0.id == id }
        }

        @MainActor
        private static func presentDetachedPreservedConflicts(_ promoted: [PendingExportPreservedConflict]) {
            guard !promoted.isEmpty else { return }
            for record in promoted {
                detachedPreservedConflicts.removeAll { $0.id == record.id }
                detachedPreservedConflicts.append(record)
                if let testPresenter = detachedPreservedConflictPresenterForTesting {
                    testPresenter(record)
                } else if !FeedbackPanelStyle.isRunningUnderXCTest
                    || ErrorFeedback.alertPresenterForTesting != nil
                    || ErrorFeedback.alertDraftPresenterForTesting != nil {
                    // R45 Host F-07: Present detached preserved conflicts through the production
                    // ErrorFeedback surface and retire the detached entry on explicit dismissal
                    // (as well as on successful recovery) so frozen HTML retries are never leaked.
                    let recordID = record.id
                    ErrorFeedback.present(
                        record.incident,
                        guidance: record.guidance,
                        recoveryTitle: record.recoveryTitle,
                        recovery: record.recoveryAction,
                        secondaryRecoveryTitle: record.secondaryRecoveryTitle,
                        secondaryRecovery: record.secondaryRecoveryAction,
                        onDismiss: {
                            Task { @MainActor in
                                Coordinator.detachedPreservedConflicts.removeAll { $0.id == recordID }
                            }
                        }
                    )
                }
            }
        }

        @MainActor
        private func promotePendingPreservedConflictsToDetached() {
            guard !pendingPreservedConflicts.isEmpty else { return }
            let promoted = pendingPreservedConflicts
            pendingPreservedConflicts.removeAll()
            Self.presentDetachedPreservedConflicts(promoted)
        }

        /// R44 Host F-12: Queues Back/Forward command intent when the fresh DOM has not yet
        /// bound its canonical `documentId`, replaying once binding completes for the same URL/generation.
        private var pendingNativeReadingNavigation: (direction: Int, generation: String?, url: URL)?
        private var effectiveAppearanceObservation: NSKeyValueObservation?
        private var systemAppearanceNotificationObserver: NSObjectProtocol?
        private weak var observedAppearanceWebView: WKWebView?

        func attachAppearanceObservation(to webView: WKWebView) {
            if observedAppearanceWebView !== webView {
                effectiveAppearanceObservation?.invalidate()
                observedAppearanceWebView = webView
                effectiveAppearanceObservation = webView.observe(\.effectiveAppearance, options: [.new]) { [weak self, weak webView] _, _ in
                    DispatchQueue.main.async {
                        guard let self, let webView else { return }
                        self.handleSystemAppearanceDidChange(in: webView)
                    }
                }
            }
            if systemAppearanceNotificationObserver == nil {
                systemAppearanceNotificationObserver = DistributedNotificationCenter.default().addObserver(
                    forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    guard let self, let webView = self.currentWebView else { return }
                    self.handleSystemAppearanceDidChange(in: webView)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak webView] in
                        guard let self, let webView else { return }
                        self.handleSystemAppearanceDidChange(in: webView)
                    }
                }
            }
        }

        /// Re-applies System appearance dynamically when macOS toggles Light/Dark Mode (#89).
        internal func handleSystemAppearanceDidChange(in webView: WKWebView) {
            guard requestedAppearanceMode == .system,
                  currentWebView === webView,
                  (isWebViewLoaded || themeJavaScriptEvaluatorForTesting != nil),
                  !isExportingPDF else { return }
            let resolvedTheme = WebRendererHost.resolvedTheme(for: webView)
            let target = ResolvedThemeTarget(mode: .system, resolvedTheme: resolvedTheme)
            if lastAppliedThemeTarget == target && (requestedThemeTarget == nil || requestedThemeTarget == target) {
                return
            }
            requestedThemeTarget = target
            if inFlightThemeTarget == nil {
                dispatchNextThemeUpdate(in: webView)
            }
        }

        deinit {
            effectiveAppearanceObservation?.invalidate()
            if let obs = systemAppearanceNotificationObserver {
                DistributedNotificationCenter.default().removeObserver(obs)
            }
            NotificationCenter.default.removeObserver(self)
            stopFileMonitoring()
            let remaining = pendingPreservedConflicts
            pendingPreservedConflicts.removeAll()
            if !remaining.isEmpty {
                DispatchQueue.main.async {
                    Task { @MainActor in
                        Coordinator.presentDetachedPreservedConflicts(remaining)
                    }
                }
            }
        }
        
        internal var readingHistoryNavigatorForTesting: ((Int) -> Void)?

        private func handleNativeReadingNavigation(direction: Int, notification: Notification) {
            guard matchesCommandTarget(notification),
                  let fileURL = currentFileURL,
                  fileURL.isFileURL,
                  let webView = currentWebView else { return }
            if let hook = readingHistoryNavigatorForTesting {
                hook(direction)
                return
            }
            // R44 Host F-12 & R46 Host F-08: While the document's first DOM commit or canonical
            // path is still pending (so the renderer has no mounted documentId yet), queue the
            // native navigation intent bound to `fileURL` (and to `committedDOMGeneration` once
            // mounted, or `nil` before first commit so it associates with the first mounted
            // generation instead of an obsolete pre-render errorRegistry UUID).
            let domMountedForCurrentFile = isDOMMountedForCurrentURL && committedDOMFileURL == fileURL
            if !domMountedForCurrentFile || committedDOMCanonicalPath == nil {
                let gen: String? = domMountedForCurrentFile ? committedDOMGeneration : nil
                pendingNativeReadingNavigation = (direction: direction, generation: gen, url: fileURL)
                return
            }
            webView.evaluateJavaScript("window.navigateReadingHistory?.(\(direction))", completionHandler: nil)
        }

        internal func triggerReadingNavigationForTesting(direction: Int) {
            guard let fileURL = currentFileURL,
                  fileURL.isFileURL,
                  let webView = currentWebView else { return }
            let domMountedForCurrentFile = isDOMMountedForCurrentURL && committedDOMFileURL == fileURL
            if !domMountedForCurrentFile || committedDOMCanonicalPath == nil {
                let gen: String? = domMountedForCurrentFile ? committedDOMGeneration : nil
                pendingNativeReadingNavigation = (direction: direction, generation: gen, url: fileURL)
                return
            }
            if let hook = readingHistoryNavigatorForTesting {
                hook(direction)
                return
            }
            webView.evaluateJavaScript("window.navigateReadingHistory?.(\(direction))", completionHandler: nil)
        }

        internal func triggerPendingReadingNavigationReplayForTesting(
            in webView: WKWebView,
            for fileURL: URL,
            canonicalPath: String,
            generation: String
        ) {
            committedDOMCanonicalPath = canonicalPath
            currentCanonicalFilePath = canonicalPath
            replayPendingReadingJourneyNavigationIfReady(
                in: webView,
                for: fileURL,
                canonicalPath: canonicalPath,
                generation: generation
            )
        }

        internal func transitionDocumentURLForTesting(to fileURL: URL?, in webView: WKWebView) {
            guard fileURL != currentFileURL else { return }
            pendingReadingJourneyNavigation = nil
            pendingReadingJourneySave = nil
            pendingNativeReadingNavigation = nil
            isDOMMountedForCurrentURL = false
            committedDOMFileURL = nil
            committedDOMCanonicalPath = nil
            committedDOMGeneration = nil
            currentCanonicalFilePath = nil
            appliedReadingSnapshotGeneration = nil
            userInteractedReadingGeneration = nil
            activeExplicitPositionNavigationSequence = nil
            pendingDeferredColdReadingRestore = false
            promotePendingPreservedConflictsToDetached()
            for notice in webView.subviews.compactMap({ $0 as? IncidentNotice }) where notice.failureKind != .rendererResources {
                notice.removeFromSuperview()
            }
            currentFileURL = fileURL
        }

        private var appliedReadingSnapshotGeneration: String? = nil
        private var userInteractedReadingGeneration: String? = nil
        /// Sequence token of an in-flight explicit heading/line/anchor jump owned by this
        /// coordinator so delayed cold-open reading history never overwrites it (R61 H-F03).
        private var activeExplicitPositionNavigationSequence: UInt64? = nil
        private var renderStartUserZoomRevisionForReading: UInt64 = 0
        private var pendingDeferredColdReadingRestore: Bool = false
        internal var lateReadingRestoreAppliedForTesting: ((ReadingSnapshot) -> Void)?

        @objc private func readingBack(_ notification: Notification) {
            handleNativeReadingNavigation(direction: -1, notification: notification)
        }

        @objc private func readingForward(_ notification: Notification) {
            handleNativeReadingNavigation(direction: 1, notification: notification)
        }
        @objc private func updateReadingJourney() {
            if let webView = currentWebView {
                ReadingJourneyBridge.update(webView)
            }
            // R60 H-F01: If deferred ReadingJourneyStore hydration finishes after a cold-open
            // render started or committed without a saved snapshot, restore the saved position and
            // zoom once for the current document as long as the user has not interacted or navigated.
            guard isWebViewLoaded,
                  isDOMMountedForCurrentURL,
                  !renderingPositionContent else {
                pendingDeferredColdReadingRestore = true
                return
            }
            applyDeferredColdReadingSnapshotIfEligible()
        }

        private func applyDeferredColdReadingSnapshotIfEligible() {
            guard isWebViewLoaded,
                  isDOMMountedForCurrentURL,
                  !renderingPositionContent,
                  activeExplicitPositionNavigationSequence == nil,
                  pendingRetryPositionAfterReload == nil,
                  let webView = currentWebView,
                  let gen = committedDOMGeneration,
                  errorRegistry.scope.uuidString == gen,
                  appliedReadingSnapshotGeneration != gen,
                  userInteractedReadingGeneration != gen,
                  let canonicalPath = committedDOMCanonicalPath ?? currentCanonicalFilePath else {
                return
            }
            let currentZoomRev = (webView as? NativeMagnifyingWebView)?.userZoomRevision ?? 0
            guard currentZoomRev == renderStartUserZoomRevisionForReading else { return }
            guard let snapshot = ReadingJourneyStore.shared.state(canonicalPath: canonicalPath) else { return }
            appliedReadingSnapshotGeneration = gen
            pendingDeferredColdReadingRestore = false
            let capturedZoomRev = renderStartUserZoomRevisionForReading
            if let hook = lateReadingRestoreAppliedForTesting {
                appliedProvisionalInitialZoom = false
                hook(snapshot)
            } else if let provider = deferredColdRestoreResultProviderForTesting {
                let outcome = provider(snapshot.object)
                let preserved = (outcome?["preservedUserViewport"] as? Bool) == true
                if preserved {
                    userInteractedReadingGeneration = gen
                } else {
                    appliedProvisionalInitialZoom = false
                    (webView as? NativeMagnifyingWebView)?.adoptRenderSnapshotZoom(
                        CGFloat(snapshot.zoom),
                        capturedUserZoomRevision: capturedZoomRev
                    )
                }
            } else {
                // R62 H-F03: Use `restoreReadingStateWithResult(..., { preserveUserViewport: true })`
                // so a deferred cold restore never undoes a deliberate user scroll that occurred
                // before the reading snapshot or canonical identity arrived.
                webView.callAsyncJavaScript(
                    """
                    window.closeDiagramFocus?.();
                    if (typeof window.restoreReadingStateWithResult === 'function') {
                        return window.restoreReadingStateWithResult(state, { preserveUserViewport: true });
                    }
                    window.restoreReadingState?.(state);
                    return { applied: true, preservedUserViewport: false };
                    """,
                    arguments: ["state": snapshot.object],
                    in: nil,
                    in: .page
                ) { [weak self, weak webView] outcome in
                    DispatchQueue.main.async {
                        guard let self, let webView,
                              self.currentWebView === webView,
                              self.committedDOMGeneration == gen else { return }
                        if case .success(let value) = outcome,
                           let dict = value as? [String: Any],
                           (dict["preservedUserViewport"] as? Bool) == true {
                            self.userInteractedReadingGeneration = gen
                            return
                        }
                        self.appliedProvisionalInitialZoom = false
                        (webView as? NativeMagnifyingWebView)?.adoptRenderSnapshotZoom(
                            CGFloat(snapshot.zoom),
                            capturedUserZoomRevision: capturedZoomRev
                        )
                    }
                }
            }
        }

        @objc private func restoreReadingJourney(_ notification:Notification) {
            guard let url=notification.object as? URL,let currentFileURL else { return }
            let incomingPath = (notification.userInfo?["canonicalPath"] as? String) ?? url.standardizedFileURL.path
            let currentPath = currentCanonicalFilePath ?? currentFileURL.standardizedFileURL.path
            guard incomingPath == currentPath || url.standardizedFileURL == currentFileURL.standardizedFileURL,
                  !renderingPositionContent,
                  let webView=currentWebView else { return }
            if let gen = committedDOMGeneration {
                appliedReadingSnapshotGeneration = gen
                userInteractedReadingGeneration = gen
                pendingDeferredColdReadingRestore = false
            }
            ReadingJourneyBridge.restore(webView, url: url, canonicalPath: currentCanonicalFilePath ?? incomingPath)
        }

        @objc private func handlePositionRequest(_ notification: Notification) {
            guard let url = notification.object as? URL, let currentFileURL else { return }
            // H34-05: When the sender selected a specific target window, ignore notifications aimed
            // at another window showing the same canonical file.
            if let targetWindowNumber = notification.userInfo?["targetWindowNumber"] as? Int,
               let myWindowNumber = currentWebView?.window?.windowNumber,
               myWindowNumber != targetWindowNumber {
                return
            }
            let incomingCanonical = notification.userInfo?["canonicalPath"] as? String
            let incomingArrivalSequence = notification.userInfo?["arrivalSequence"] as? UInt64
            func isNotificationCurrent(forCanonicalPath canonicalPath: String?) -> Bool {
                guard let seq = incomingArrivalSequence, let canonicalPath else { return true }
                return DocumentPositionStore.shared.isArrivalCurrent(seq, forCanonicalPath: canonicalPath)
                    && DocumentPositionStore.searchRequests.isArrivalCurrent(seq, forCanonicalPath: canonicalPath)
                    && DocumentWindowPlacementStore.shared.isArrivalCurrent(seq, forCanonicalPath: canonicalPath)
            }
            if let incomingCanonical, let currentCanonical = currentCanonicalFilePath {
                guard incomingCanonical == currentCanonical,
                      isNotificationCurrent(forCanonicalPath: incomingCanonical) else { return }
                applyMatchedPositionNotification(for: currentFileURL, canonicalPath: incomingCanonical)
                return
            }
            if url.standardizedFileURL == currentFileURL.standardizedFileURL {
                let effectiveCanonical = incomingCanonical ?? currentCanonicalFilePath
                guard isNotificationCurrent(forCanonicalPath: effectiveCanonical) else { return }
                if currentCanonicalFilePath == nil, let incomingCanonical {
                    currentCanonicalFilePath = incomingCanonical
                }
                applyMatchedPositionNotification(for: currentFileURL, canonicalPath: effectiveCanonical)
                return
            }
            // Never resolve symlinks synchronously on the main thread when comparing different raw URLs (H11-11).
            guard DocumentPositionStore.shared.hasPendingRequests || DocumentPositionStore.searchRequests.hasPendingRequests else {
                return
            }
            let expectedScope = errorRegistry.scope
            let expectedURL = currentFileURL
            let knownCurrentCanonical = currentCanonicalFilePath
            positionResolutionIOQueue.async { [weak self] in
                let targetCanon = incomingCanonical ?? DocumentOpenSupport.canonicalPhysicalPath(for: url)
                let currentCanon = knownCurrentCanonical ?? DocumentOpenSupport.canonicalPhysicalPath(for: expectedURL)
                guard targetCanon == currentCanon else { return }
                DispatchQueue.main.async {
                    guard let self,
                          self.currentFileURL == expectedURL,
                          self.errorRegistry.scope == expectedScope,
                          isNotificationCurrent(forCanonicalPath: currentCanon) else { return }
                    if self.currentCanonicalFilePath == nil {
                        self.currentCanonicalFilePath = currentCanon
                    }
                    self.applyMatchedPositionNotification(for: expectedURL, canonicalPath: currentCanon)
                }
            }
        }

        private func applyMatchedPositionNotification(for fileURL: URL, canonicalPath: String?) {
            // Track both pending position AND search IDs before initial render readiness completes so
            // closing the window early discards both queued requests cleanly without main-thread symlink I/O (H9-05, H10-06, H12-23).
            // Also invalidate active position/search attempts whenever an accepted open cleared the
            // corresponding store intent so superseded jumps and Find waits cannot report failure (H27-16).
            if let pendingPos = DocumentPositionStore.shared.peek(for: fileURL, canonicalPath: canonicalPath, allowBlockingResolve: false) {
                if !DocumentPositionStore.shared.isClaimedByOther(
                    for: fileURL,
                    id: pendingPos.id,
                    claimantID: coordinatorClaimantID,
                    canonicalPath: canonicalPath,
                    allowBlockingResolve: false
                ) {
                    pendingRetryPositionAfterReload = nil
                    pendingFindAfterReload = nil
                    trackPendingPosition(id: pendingPos.id, url: fileURL, canonicalPath: canonicalPath)
                }
            } else {
                latestPositionNavigationSequence &+= 1
                activeExplicitPositionNavigationSequence = nil
                pendingRetryPositionAfterReload = nil
                pendingFindAfterReload = nil
                clearTrackedPendingPosition(discardPendingRequest: false)
            }
            if let pendingSearch = DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: canonicalPath, allowBlockingResolve: false) {
                if !DocumentPositionStore.searchRequests.isClaimedByOther(
                    for: fileURL,
                    id: pendingSearch.id,
                    claimantID: coordinatorClaimantID,
                    canonicalPath: canonicalPath,
                    allowBlockingResolve: false
                ) {
                    trackPendingSearch(id: pendingSearch.id, url: fileURL, canonicalPath: canonicalPath)
                }
            } else {
                pendingSearchEvalSequence &+= 1
                latestSearchAttemptID = nil
                clearActiveOverlayWait(discardPendingRequest: false)
                clearTrackedPendingSearch(discardPendingRequest: false)
            }
            guard isWebViewLoaded,
                  isDOMMountedForCurrentURL,
                  committedDOMFileURL == fileURL,
                  !renderingPositionContent,
                  let webView = currentWebView else { return }
            applyPendingPosition(in: webView, for: fileURL, canonicalPath: canonicalPath)
        }

        private func trackPendingPosition(id: UUID, url: URL, canonicalPath: String?) {
            if let oldID = trackedPendingPositionID, oldID != id, let oldURL = trackedPendingPositionURL {
                DocumentPositionStore.shared.discard(for: oldURL, id: oldID, claimantID: coordinatorClaimantID, canonicalPath: trackedPendingPositionCanonicalPath, allowBlockingResolve: false)
            }
            trackedPendingPositionID = id
            trackedPendingPositionURL = url
            trackedPendingPositionCanonicalPath = canonicalPath
        }

        private func clearTrackedPendingPosition(discardPendingRequest: Bool) {
            if let id = trackedPendingPositionID,
               let url = trackedPendingPositionURL {
                if discardPendingRequest {
                    DocumentPositionStore.shared.discard(for: url, id: id, claimantID: coordinatorClaimantID, canonicalPath: trackedPendingPositionCanonicalPath, allowBlockingResolve: false)
                } else {
                    DocumentPositionStore.shared.releaseClaim(for: url, id: id, claimantID: coordinatorClaimantID, canonicalPath: trackedPendingPositionCanonicalPath, allowBlockingResolve: false)
                }
            }
            trackedPendingPositionID = nil
            trackedPendingPositionURL = nil
            trackedPendingPositionCanonicalPath = nil
        }

        private func trackPendingSearch(id: UUID, url: URL, canonicalPath: String?) {
            if let oldID = trackedPendingSearchID, oldID != id, let oldURL = trackedPendingSearchURL {
                DocumentPositionStore.searchRequests.discard(for: oldURL, id: oldID, claimantID: coordinatorClaimantID, canonicalPath: trackedPendingSearchCanonicalPath, allowBlockingResolve: false)
            }
            trackedPendingSearchID = id
            trackedPendingSearchURL = url
            trackedPendingSearchCanonicalPath = canonicalPath
        }

        private func clearTrackedPendingSearch(discardPendingRequest: Bool) {
            if let id = trackedPendingSearchID,
               let url = trackedPendingSearchURL {
                if discardPendingRequest {
                    DocumentPositionStore.searchRequests.discard(for: url, id: id, claimantID: coordinatorClaimantID, canonicalPath: trackedPendingSearchCanonicalPath, allowBlockingResolve: false)
                } else {
                    DocumentPositionStore.searchRequests.releaseClaim(for: url, id: id, claimantID: coordinatorClaimantID, canonicalPath: trackedPendingSearchCanonicalPath, allowBlockingResolve: false)
                }
            }
            trackedPendingSearchID = nil
            trackedPendingSearchURL = nil
            trackedPendingSearchCanonicalPath = nil
        }

        internal func navigateToExplicitPosition(
            _ position: DocumentPosition,
            in webView: WKWebView,
            for fileURL: URL,
            canonicalPath: String?,
            pendingID: UUID?
        ) {
            latestPositionNavigationSequence &+= 1
            pendingRetryPositionAfterReload = nil
            pendingFindAfterReload = nil
            let seq = latestPositionNavigationSequence
            let capturedScope = errorRegistry.scope
            // R61 H-F03: Block competing cold-open reading history restores immediately while
            // this coordinator owns an explicit heading/line/anchor navigation (including post-commit
            // notifications, late canonical binding, and explicit retries).
            activeExplicitPositionNavigationSequence = seq
            pendingDeferredColdReadingRestore = false
            if let gen = committedDOMGeneration, errorRegistry.scope.uuidString == gen {
                userInteractedReadingGeneration = gen
            }
            let runNav: (DocumentPosition, @escaping (Result<Any, Error>) -> Void) -> Void = positionNavigatorForTesting ?? { pos, cb in
                webView.callAsyncJavaScript(
                    "return window.navigateDocumentPosition(target);",
                    arguments: ["target": pos.arguments],
                    in: nil,
                    in: .page,
                    completionHandler: cb
                )
            }
            var settled = false
            var timeoutWork: DispatchWorkItem?
            let finishNav: (Result<Any, Error>) -> Void = { [weak self, weak webView] result in
                guard !settled else { return }
                settled = true
                timeoutWork?.cancel()
                timeoutWork = nil
                guard let self else { return }
                if self.activeExplicitPositionNavigationSequence == seq {
                    self.activeExplicitPositionNavigationSequence = nil
                }
                guard self.latestPositionNavigationSequence == seq,
                      let webView,
                      self.currentWebView === webView,
                      self.currentFileURL == fileURL,
                      self.errorRegistry.scope == capturedScope else {
                    return
                }
                let domMounted = self.isDOMMountedForCurrentURL && self.committedDOMFileURL == fileURL
                if let pendingID {
                    // H27-16: Verify this store-backed navigation is still owned before acting on
                    // any completion (including failures or missing targets) so a superseded jump
                    // cleared by a newer plain open never reports an obsolete failure notice!
                    guard DocumentPositionStore.shared.peek(for: fileURL, canonicalPath: canonicalPath, allowBlockingResolve: false)?.id == pendingID else {
                        if self.trackedPendingPositionID == pendingID {
                            self.clearTrackedPendingPosition(discardPendingRequest: false)
                        }
                        return
                    }
                    if domMounted {
                        DocumentPositionStore.shared.discard(for: fileURL, id: pendingID, claimantID: self.coordinatorClaimantID, canonicalPath: canonicalPath)
                        if self.trackedPendingPositionID == pendingID {
                            self.clearTrackedPendingPosition(discardPendingRequest: false)
                        }
                    }
                }
                let positionNoticeGroupKey = "position-jump:\(capturedScope.uuidString)"
                switch result {
                case .failure(let error):
                    let nsError = error as NSError
                    os_log("Position navigation failed (domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                    // Retire any superseded position-jump notice from an earlier scope before
                    // showing the latest failure so older notices never accumulate (H32-06).
                    for n in webView.subviews.compactMap({ $0 as? IncidentNotice })
                        where !n.isFallbackOverlay
                            && (n.noticeGroupKey?.hasPrefix("position-jump:") == true)
                            && n.noticeGroupKey != positionNoticeGroupKey {
                        n.removeFromSuperview()
                    }
                    // Retain/retry this explicit position handoff on transport error or native timeout (H11-35, H22-17, H23-08, H31-07, H32-06).
                    // Bind the Try Again action to the mounted file and `seq` (not the pre-reload scope)
                    // so reloading the same file keeps Try Again executable while any newer explicit
                    // position jump still supersedes this attempt cleanly.
                    self.showFailure(
                        .search,
                        guidance: "Could not jump to the requested position in this document. Try again.",
                        error: error,
                        recoveryTitle: "Try Again",
                        recovery: { [weak self, weak webView] in
                            guard let self, let webView,
                                  self.currentWebView === webView,
                                  self.currentFileURL == fileURL else { return }
                            guard self.latestPositionNavigationSequence == seq else {
                                for n in webView.subviews.compactMap({ $0 as? IncidentNotice })
                                    where !n.isFallbackOverlay && n.noticeGroupKey == positionNoticeGroupKey {
                                    n.removeFromSuperview()
                                }
                                return
                            }
                            for n in webView.subviews.compactMap({ $0 as? IncidentNotice })
                                where !n.isFallbackOverlay && (n.noticeGroupKey?.hasPrefix("position-jump:") == true) {
                                n.removeFromSuperview()
                            }
                            if !self.isDOMMountedForCurrentURL {
                                // H33-09: Keep a one-shot retry target bound to this file and
                                // navigation sequence across renderer reconstruction so the reload
                                // completes the requested jump instead of dropping it.
                                self.pendingRetryPositionAfterReload = (fileURL: fileURL, sequence: seq, position: position)
                                self.retryPreview()
                                return
                            }
                            self.navigateToExplicitPosition(
                                position,
                                in: webView,
                                for: fileURL,
                                canonicalPath: self.currentCanonicalFilePath ?? canonicalPath,
                                pendingID: nil
                            )
                        },
                        dismissesOnRecovery: false,
                        onDismiss: { [weak self] in
                            if self?.pendingRetryPositionAfterReload?.sequence == seq {
                                self?.pendingRetryPositionAfterReload = nil
                            }
                        },
                        attemptSequence: seq,
                        noticeGroupKey: positionNoticeGroupKey
                    )
                case .success(let value):
                    let found = (value as? Bool) == true
                    os_log("Position navigation found target=%{public}d", log: self.logger, type: .info, found ? 1 : 0)
                    if found {
                        // H31-07, H32-06: Retire any superseded position-jump notice across scopes
                        // for this document while leaving independent Find failures and feedback
                        // fallback overlays intact.
                        for n in webView.subviews.compactMap({ $0 as? IncidentNotice })
                            where !n.isFallbackOverlay && (n.noticeGroupKey?.hasPrefix("position-jump:") == true) {
                            n.removeFromSuperview()
                        }
                    } else {
                        for n in webView.subviews.compactMap({ $0 as? IncidentNotice })
                            where !n.isFallbackOverlay
                                && (n.noticeGroupKey?.hasPrefix("position-jump:") == true)
                                && n.noticeGroupKey != positionNoticeGroupKey {
                            n.removeFromSuperview()
                        }
                        // Surface missing heading/line target with Find bound to the mounted file
                        // so same-file rerenders keep Find working; retain the notice until Find
                        // actually confirms opening (`true`) or a later position jump succeeds (H11-35, H14-12, H16-13, H23-08, H31-07).
                        self.showFailure(
                            .search,
                            guidance: "The linked heading or line could not be found in this document.",
                            recoveryTitle: "Find...",
                            recovery: { [weak self, weak webView] in
                                guard let self, let webView,
                                      self.currentWebView === webView,
                                      self.currentFileURL == fileURL else { return }
                                if !self.isDOMMountedForCurrentURL {
                                    // H-10: Queue a one-shot window- and URL-scoped explicit Find
                                    // replay bound to this missing-target notice so reloading after
                                    // WebContent loss actually opens Find when the DOM commits!
                                    self.pendingFindAfterReload = (fileURL: fileURL, missingTargetNoticeGroupKey: positionNoticeGroupKey)
                                    self.retryPreview()
                                    return
                                }
                                self.showSearchExplicitly(in: webView, retiringMissingTargetGroupKey: positionNoticeGroupKey)
                            },
                            dismissesOnRecovery: false,
                            onDismiss: { [weak self] in
                                if self?.pendingFindAfterReload?.missingTargetNoticeGroupKey == positionNoticeGroupKey {
                                    self?.pendingFindAfterReload = nil
                                }
                            },
                            attemptSequence: seq,
                            noticeGroupKey: positionNoticeGroupKey
                        )
                    }
                }
            }
            // Arm a native completion deadline tied to `seq`, WebView, scope, and URL so a stalled
            // renderer never leaves position handoff pending silently or allows late jumps (H22-17).
            let deadline = max(0.05, positionNavigationTimeoutForTesting ?? 15.0)
            let work = DispatchWorkItem {
                finishNav(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
            }
            timeoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + deadline, execute: work)
            runNav(position) { result in
                if Thread.isMainThread {
                    finishNav(result)
                } else {
                    DispatchQueue.main.async { finishNav(result) }
                }
            }
        }

        @discardableResult
        internal func applyPendingPosition(in webView: WKWebView, for fileURL: URL, canonicalPath: String? = nil) -> Bool {
            let resolvedCanonical = canonicalPath ?? currentCanonicalFilePath
            if let window = webView.window {
                WindowAccessor.applyPendingSearchPlacement(to: window, for: fileURL, canonicalPath: resolvedCanonical, allowBlockingSymlinkResolution: false)
            }
            var matchedAny = false
            var startedExplicitPositionNavigation = false
            if let peeked = DocumentPositionStore.shared.peek(for: fileURL, canonicalPath: resolvedCanonical, allowBlockingResolve: false) {
                // H34-05: Atomically claim before evaluating JavaScript so two mounted windows of
                // the same canonical file never both scroll to the same position request.
                if DocumentPositionStore.shared.claim(
                    for: fileURL,
                    id: peeked.id,
                    claimantID: coordinatorClaimantID,
                    canonicalPath: resolvedCanonical,
                    allowBlockingResolve: false
                ) {
                    pendingRetryPositionAfterReload = nil
                    matchedAny = true
                    startedExplicitPositionNavigation = true
                    trackPendingPosition(id: peeked.id, url: fileURL, canonicalPath: resolvedCanonical)
                    navigateToExplicitPosition(peeked.position, in: webView, for: fileURL, canonicalPath: resolvedCanonical, pendingID: peeked.id)
                } else {
                    matchedAny = true
                }
            } else if let anchor = PendingAnchorStore.shared.consume(for: fileURL.path) {
                pendingRetryPositionAfterReload = nil
                matchedAny = true
                startedExplicitPositionNavigation = true
                navigateToExplicitPosition(.anchor(anchor), in: webView, for: fileURL, canonicalPath: resolvedCanonical, pendingID: nil)
            } else if let retryTarget = pendingRetryPositionAfterReload {
                pendingRetryPositionAfterReload = nil
                if retryTarget.fileURL == fileURL && retryTarget.sequence == latestPositionNavigationSequence {
                    matchedAny = true
                    startedExplicitPositionNavigation = true
                    navigateToExplicitPosition(retryTarget.position, in: webView, for: fileURL, canonicalPath: resolvedCanonical, pendingID: nil)
                }
            }
            if let pendingSearch = DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: resolvedCanonical, allowBlockingResolve: false) {
                // H34-05: Claim Find atomically before calling makeFirstResponder or JS so a
                // second window displaying the same file never opens Find or steals focus.
                if DocumentPositionStore.searchRequests.claim(
                    for: fileURL,
                    id: pendingSearch.id,
                    claimantID: coordinatorClaimantID,
                    canonicalPath: resolvedCanonical,
                    allowBlockingResolve: false
                ) {
                    pendingFindAfterReload = nil
                    matchedAny = true
                    trackPendingSearch(id: pendingSearch.id, url: fileURL, canonicalPath: resolvedCanonical)
                    attemptPendingSearch(in: webView, for: fileURL, requestID: pendingSearch.id, canonicalPath: resolvedCanonical)
                } else {
                    matchedAny = true
                }
            } else if let pendingFind = pendingFindAfterReload {
                // H-10: Drain queued explicit Find from a missing-heading notice after renderer reload.
                pendingFindAfterReload = nil
                if pendingFind.fileURL == fileURL {
                    matchedAny = true
                    showSearchExplicitly(in: webView, retiringMissingTargetGroupKey: pendingFind.missingTargetNoticeGroupKey)
                }
            }
            // H12-23, H27-13, H-16 & R48 Host F-03: Route position/search canonical fallback through
            // the independent coalescing/queueing canonical lookup limiter (never gated on unrelated
            // image-analysis worker saturation).
            if !matchedAny, resolvedCanonical == nil,
               (DocumentPositionStore.shared.hasPendingRequests
                || DocumentPositionStore.searchRequests.hasPendingRequests
                || DocumentWindowPlacementStore.shared.hasPendingPlacements) {
                let expectedScope = errorRegistry.scope
                let capturedURLIdentityGen = documentURLIdentityGeneration
                canonicalLookupGeneration &+= 1
                let lookupGen = canonicalLookupGeneration
                let resolver = canonicalPathResolverForTesting ?? { DocumentOpenSupport.canonicalPhysicalPath(for: $0) }
                let slotKey = "position:\(capturedURLIdentityGen)"
                _ = requestCoalescedCanonicalPathLookup(for: fileURL, identityGeneration: capturedURLIdentityGen, slotKey: slotKey, resolver: resolver) { [weak self, weak webView] resolved in
                    DispatchQueue.main.async {
                        guard let self, let webView,
                              self.canonicalLookupGeneration == lookupGen,
                              self.documentURLIdentityGeneration == capturedURLIdentityGen,
                              self.currentWebView === webView,
                              self.currentFileURL == fileURL,
                              self.errorRegistry.scope == expectedScope else { return }
                        self.currentCanonicalFilePath = resolved
                        _ = self.applyPendingPosition(in: webView, for: fileURL, canonicalPath: resolved)
                    }
                }
            }
            return startedExplicitPositionNavigation
        }

        private func clearActiveOverlayWait(discardPendingRequest: Bool) {
            if discardPendingRequest,
               let id = activeOverlayWaitSearchID,
               let url = activeOverlayWaitFileURL {
                DocumentPositionStore.searchRequests.discard(for: url, id: id, claimantID: coordinatorClaimantID, canonicalPath: activeOverlayWaitCanonicalPath, allowBlockingResolve: false)
            }
            activeOverlayWaitAttemptToken &+= 1
            activeOverlayWaitSearchID = nil
            activeOverlayWaitScope = nil
            activeOverlayWaitFileURL = nil
            activeOverlayWaitCanonicalPath = nil
        }

        private func clearPendingHTMLSavePresentation() {
            pendingHTMLSavePresentation = nil
            for obs in htmlVisibilityObservers {
                NotificationCenter.default.removeObserver(obs)
            }
            htmlVisibilityObservers.removeAll()
        }

        private func retireExportNotices(kind: FailureKind, upToAttempt attemptSequence: UInt64) {
            guard let webView = currentWebView else { return }
            for notice in webView.subviews.compactMap({ $0 as? IncidentNotice })
                where notice.failureKind == kind
                    && !notice.isFallbackOverlay
                    && !(notice.noticeGroupKey?.hasPrefix("pdf-commit-") ?? false)
                    && !(notice.noticeGroupKey?.hasPrefix(Self.preservedConflictNoticeGroupPrefix) ?? false)
                    && notice.attemptSequence <= attemptSequence {
                notice.removeFromSuperview()
            }
        }

        /// Explicit search trigger script returning `false` when neither search API is mounted (H17-24).
        internal static let explicitSearchScript = "typeof window.showSearch === 'function' ? Boolean(window.showSearch()) : (typeof window.toggleSearch === 'function' ? Boolean(window.toggleSearch()) : false);"

        private var pendingSearchEvalSequence: UInt64 = 0

        /// Attempts to show search for a pending handoff request without consuming it when a modal
        /// overlay (Help or Diagram Focus) is open; delegates overlay availability to the renderer's
        /// own `window.waitForSearchAvailable` predicate (avoiding DOM selector drift spin loops) and
        /// discards only the matching request ID on timeout, error, file replacement, or teardown (H8-01, H8-02).
        private static let findNoticeGroupKey = "document-find"

        private func retireFindNotices(in webView: WKWebView, alsoRetiringGroupKey extraGroupKey: String? = nil) {
            for n in webView.subviews.compactMap({ $0 as? IncidentNotice })
                where !n.isFallbackOverlay && n.failureKind == .search {
                let isFindNotice = (n.noticeGroupKey == nil || n.noticeGroupKey == Self.findNoticeGroupKey)
                let matchesExtra = (extraGroupKey != nil && n.noticeGroupKey == extraGroupKey)
                if isFindNotice || matchesExtra {
                    n.removeFromSuperview()
                }
            }
        }

        internal func showSearchExplicitly(
            in webView: WKWebView,
            allowOverlayWait: Bool = true,
            retiringMissingTargetGroupKey: String? = nil,
            evaluator: ((String, @escaping (Any?, Error?) -> Void) -> Void)? = nil,
            waitEvaluator: ((String, @escaping (Result<Any, Error>) -> Void) -> Void)? = nil
        ) {
            let capturedURL = currentFileURL
            let capturedScope = errorRegistry.scope
            let attemptID = UUID()
            latestSearchAttemptID = attemptID
            if let hook = searchExplicitlyOpenedHookForTesting {
                hook()
                return
            }
            let runEval: (String, @escaping (Any?, Error?) -> Void) -> Void = evaluator ?? { js, cb in
                webView.evaluateJavaScript(js, completionHandler: cb)
            }
            func removeSearchNoticesIfCurrent() {
                self.retireFindNotices(in: webView, alsoRetiringGroupKey: retiringMissingTargetGroupKey)
            }
            func presentSearchRetryFailure(error: Error?) {
                self.showFailure(.search, error: error, recoveryTitle: "Find...", recovery: { [weak self, weak webView] in
                    guard let self, let webView else { return }
                    self.showSearchExplicitly(
                        in: webView,
                        allowOverlayWait: true,
                        retiringMissingTargetGroupKey: retiringMissingTargetGroupKey,
                        evaluator: evaluator,
                        waitEvaluator: waitEvaluator
                    )
                }, dismissesOnRecovery: false, noticeGroupKey: Self.findNoticeGroupKey)
            }
            webView.window?.makeFirstResponder(webView)
            var evalSettled = false
            var evalTimeoutWork: DispatchWorkItem?
            let finishEval: (Any?, Error?) -> Void = { [weak self, weak webView] value, error in
                guard !evalSettled else { return }
                evalSettled = true
                evalTimeoutWork?.cancel()
                evalTimeoutWork = nil
                guard let self, let webView else { return }
                guard self.latestSearchAttemptID == attemptID,
                      (self.currentWebView === webView || evaluator != nil || waitEvaluator != nil),
                      self.currentFileURL == capturedURL,
                      self.errorRegistry.scope == capturedScope else { return }
                if let error {
                    presentSearchRetryFailure(error: error)
                    return
                }
                if (value as? Bool) == true {
                    removeSearchNoticesIfCurrent()
                    return
                }
                // Renderer returned `false` (e.g. Help or Diagram Focus modal open): keep the
                // Find notice intact (ignoring unrelated position-jump notices), wait boundedly
                // for overlay dismissal, and retry once (H16-13, H22-17, H33-10).
                guard allowOverlayWait else {
                    let hasExistingFindNotice = webView.subviews.compactMap { $0 as? IncidentNotice }.contains {
                        !$0.isFallbackOverlay
                            && $0.failureKind == .search
                            && ($0.noticeGroupKey == Self.findNoticeGroupKey || $0.noticeGroupKey == nil)
                    }
                    if !hasExistingFindNotice {
                        presentSearchRetryFailure(error: nil)
                    }
                    return
                }
                let waitJS = "return typeof window.waitForSearchAvailable === 'function' ? window.waitForSearchAvailable(15000) : false;"
                let runWait: (String, @escaping (Result<Any, Error>) -> Void) -> Void = waitEvaluator ?? { js, cb in
                    webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page, completionHandler: cb)
                }
                var waitSettled = false
                var waitTimeoutWork: DispatchWorkItem?
                let finishWait: (Result<Any, Error>) -> Void = { [weak self, weak webView] waitOutcome in
                    guard !waitSettled else { return }
                    waitSettled = true
                    waitTimeoutWork?.cancel()
                    waitTimeoutWork = nil
                    guard let self, let webView,
                          self.latestSearchAttemptID == attemptID,
                          (self.currentWebView === webView || evaluator != nil || waitEvaluator != nil),
                          self.currentFileURL == capturedURL,
                          self.errorRegistry.scope == capturedScope else { return }
                    if case .success(let available) = waitOutcome, (available as? Bool) == true {
                        // H34-09: Forward `retiringMissingTargetGroupKey` through overlay wait retry
                        // so closing Help/Diagram Focus and opening Find retires the position-jump notice.
                        self.showSearchExplicitly(
                            in: webView,
                            allowOverlayWait: false,
                            retiringMissingTargetGroupKey: retiringMissingTargetGroupKey,
                            evaluator: evaluator,
                            waitEvaluator: waitEvaluator
                        )
                    } else if case .failure(let err) = waitOutcome {
                        presentSearchRetryFailure(error: err)
                    } else if !webView.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: {
                        !$0.isFallbackOverlay
                            && $0.failureKind == .search
                            && ($0.noticeGroupKey == Self.findNoticeGroupKey || $0.noticeGroupKey == nil)
                    }) {
                        // H-20: Use the same Find-group predicate as `allowOverlayWait == false` so
                        // an unrelated missing-heading notice never hides a timed-out Find failure.
                        presentSearchRetryFailure(error: nil)
                    }
                }
                let waitDeadline = max(0.05, self.searchOverlayWaitTimeoutForTesting ?? 20.0)
                let waitWork = DispatchWorkItem {
                    finishWait(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                }
                waitTimeoutWork = waitWork
                DispatchQueue.main.asyncAfter(deadline: .now() + waitDeadline, execute: waitWork)
                runWait(waitJS) { waitOutcome in
                    DispatchQueue.main.async { finishWait(waitOutcome) }
                }
            }
            let evalDeadline = max(0.05, searchEvaluationTimeoutForTesting ?? 15.0)
            let evalWork = DispatchWorkItem {
                finishEval(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            }
            evalTimeoutWork = evalWork
            DispatchQueue.main.asyncAfter(deadline: .now() + evalDeadline, execute: evalWork)
            runEval(Self.explicitSearchScript) { value, error in
                if Thread.isMainThread {
                    finishEval(value, error)
                } else {
                    DispatchQueue.main.async { finishEval(value, error) }
                }
            }
        }

        internal func attemptPendingSearch(
            in webView: WKWebView,
            for fileURL: URL,
            requestID: UUID,
            canonicalPath: String? = nil,
            allowRetry: Bool = true,
            evaluator: ((String, @escaping (Any?, Error?) -> Void) -> Void)? = nil,
            waitEvaluator: ((String, @escaping (Result<Any, Error>) -> Void) -> Void)? = nil
        ) {
            let resolvedCanonical = canonicalPath ?? currentCanonicalFilePath
            let capturedScope = errorRegistry.scope
            latestSearchAttemptID = requestID
            pendingSearchEvalSequence &+= 1
            let evalSeq = pendingSearchEvalSequence
            let runEval: (String, @escaping (Any?, Error?) -> Void) -> Void = evaluator ?? { js, cb in
                webView.evaluateJavaScript(js, completionHandler: cb)
            }
            webView.window?.makeFirstResponder(webView)
            var evalSettled = false
            var evalTimeoutWork: DispatchWorkItem?
            let finishPendingEval: (Any?, Error?) -> Void = { [weak self, weak webView] value, error in
                guard !evalSettled else { return }
                evalSettled = true
                evalTimeoutWork?.cancel()
                evalTimeoutWork = nil
                // Validate evaluation sequence, scope, webView, URL, and requestID BEFORE any
                // store discard or wait-state mutation on ALL return paths so a late callback from
                // an earlier render can never discard a newer render's active request/wait (H17-23, H22-17).
                guard let self, let webView else {
                    return
                }
                guard self.pendingSearchEvalSequence == evalSeq,
                      self.latestSearchAttemptID == requestID,
                      self.errorRegistry.scope == capturedScope,
                      (self.currentWebView === webView || evaluator != nil || waitEvaluator != nil),
                      (self.currentFileURL == fileURL || evaluator != nil || waitEvaluator != nil) else {
                    return
                }
                if let error {
                    let nsError = error as NSError
                    os_log("Document search failed (domain=%{public}@ code=%ld)", log: self.logger,
                           type: .error, nsError.domain, nsError.code)
                    let stillOwned = DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: resolvedCanonical, allowBlockingResolve: false)?.id == requestID
                    if stillOwned {
                        DocumentPositionStore.searchRequests.discard(
                            for: fileURL,
                            id: requestID,
                            claimantID: self.coordinatorClaimantID,
                            canonicalPath: resolvedCanonical,
                            allowBlockingResolve: false
                        )
                    }
                    if self.activeOverlayWaitSearchID == requestID {
                        self.clearActiveOverlayWait(discardPendingRequest: false)
                    }
                    if self.trackedPendingSearchID == requestID {
                        self.clearTrackedPendingSearch(discardPendingRequest: false)
                    }
                    guard stillOwned else { return }
                    self.showFailure(.search, error: error, recoveryTitle: "Find...", recovery: { [weak self, weak webView] in
                        guard let self, let webView else { return }
                        self.showSearchExplicitly(in: webView)
                    }, noticeGroupKey: Self.findNoticeGroupKey)
                    return
                }
                if (value as? Bool) == true {
                    let stillOwned = DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: resolvedCanonical, allowBlockingResolve: false)?.id == requestID
                    if stillOwned {
                        DocumentPositionStore.searchRequests.discard(
                            for: fileURL,
                            id: requestID,
                            claimantID: self.coordinatorClaimantID,
                            canonicalPath: resolvedCanonical,
                            allowBlockingResolve: false
                        )
                    }
                    if self.activeOverlayWaitSearchID == requestID {
                        self.clearActiveOverlayWait(discardPendingRequest: false)
                    }
                    if self.trackedPendingSearchID == requestID {
                        self.clearTrackedPendingSearch(discardPendingRequest: false)
                    }
                    // H33-10 & R44 Host F-13: Retire prior Find failure notices only when this
                    // request still owns the document's search slot (never on a superseded callback).
                    if stillOwned {
                        self.retireFindNotices(in: webView)
                    }
                    return
                }
                // Recheck live request ID BEFORE installing any wait (H9-05, H11-10, H17-23).
                guard DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: resolvedCanonical, allowBlockingResolve: false)?.id == requestID else {
                    if self.activeOverlayWaitSearchID == requestID && self.activeOverlayWaitScope == capturedScope {
                        self.clearActiveOverlayWait(discardPendingRequest: false)
                    }
                    if self.trackedPendingSearchID == requestID {
                        self.clearTrackedPendingSearch(discardPendingRequest: false)
                    }
                    return
                }
                // Preserve unit-test compatibility when only `evaluator` is injected without a wait evaluator.
                if evaluator != nil && waitEvaluator == nil { return }
                guard allowRetry else {
                    DocumentPositionStore.searchRequests.discard(for: fileURL, id: requestID, claimantID: self.coordinatorClaimantID, canonicalPath: resolvedCanonical, allowBlockingResolve: false)
                    if self.activeOverlayWaitSearchID == requestID {
                        self.clearActiveOverlayWait(discardPendingRequest: false)
                    }
                    if self.trackedPendingSearchID == requestID {
                        self.clearTrackedPendingSearch(discardPendingRequest: false)
                    }
                    // Terminal false for the still-current Find request (e.g. an overlay reopened
                    // before the single retry): surface scoped Find recovery + feedback (H20-14).
                    self.showFailure(.search, error: nil, recoveryTitle: "Find...", recovery: { [weak self, weak webView] in
                        guard let self, let webView else { return }
                        self.showSearchExplicitly(in: webView)
                    }, noticeGroupKey: Self.findNoticeGroupKey)
                    return
                }
                if self.activeOverlayWaitSearchID == requestID {
                    // If the same request ID is already waiting in the SAME render scope, coalesce;
                    // if a same-file rerender promoted a NEW scope while Help/overlay remained open,
                    // replace the obsolete waiter WITHOUT discarding the store entry (H12-08).
                    if self.activeOverlayWaitScope == capturedScope {
                        return
                    }
                    self.clearActiveOverlayWait(discardPendingRequest: false)
                } else if self.activeOverlayWaitSearchID != nil {
                    self.clearActiveOverlayWait(discardPendingRequest: true)
                }
                self.activeOverlayWaitAttemptToken &+= 1
                let waitToken = self.activeOverlayWaitAttemptToken
                self.activeOverlayWaitSearchID = requestID
                self.activeOverlayWaitScope = capturedScope
                self.activeOverlayWaitFileURL = fileURL
                self.activeOverlayWaitCanonicalPath = resolvedCanonical

                let waitJS = "return typeof window.waitForSearchAvailable === 'function' ? window.waitForSearchAvailable(60000) : false;"
                let runWait: (String, @escaping (Result<Any, Error>) -> Void) -> Void = waitEvaluator ?? { js, cb in
                    webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page, completionHandler: cb)
                }
                var waitSettled = false
                var waitTimeoutWork: DispatchWorkItem?
                let capturedClaimantID = self.coordinatorClaimantID
                let finishOverlayWait: (Result<Any, Error>) -> Void = { [weak self, weak webView] outcome in
                    guard !waitSettled else { return }
                    waitSettled = true
                    waitTimeoutWork?.cancel()
                    waitTimeoutWork = nil
                    guard let self else {
                        DocumentPositionStore.searchRequests.discard(for: fileURL, id: requestID, claimantID: capturedClaimantID, canonicalPath: resolvedCanonical, allowBlockingResolve: false)
                        return
                    }
                    // Only the CURRENT waiter attempt token may consume or discard the store entry (H12-08, H22-17).
                    guard self.activeOverlayWaitAttemptToken == waitToken,
                          self.activeOverlayWaitSearchID == requestID else { return }
                    self.clearActiveOverlayWait(discardPendingRequest: false)
                    guard let webView,
                          self.latestSearchAttemptID == requestID,
                          (self.currentWebView === webView || waitEvaluator != nil),
                          (self.currentFileURL == fileURL || waitEvaluator != nil) else {
                        DocumentPositionStore.searchRequests.discard(for: fileURL, id: requestID, claimantID: self.coordinatorClaimantID, canonicalPath: resolvedCanonical, allowBlockingResolve: false)
                        return
                    }
                    if self.errorRegistry.scope != capturedScope {
                        switch outcome {
                        case .success(let closed) where (closed as? Bool) == true:
                            if self.requestedNativeGeneration == self.lastCommittedNativeGeneration,
                               !self.renderingPositionContent {
                                guard let live = DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: resolvedCanonical, allowBlockingResolve: false),
                                      live.id == requestID else { return }
                                self.attemptPendingSearch(
                                    in: webView,
                                    for: fileURL,
                                    requestID: requestID,
                                    canonicalPath: resolvedCanonical,
                                    allowRetry: false,
                                    evaluator: evaluator,
                                    waitEvaluator: waitEvaluator
                                )
                            }
                            return
                        default:
                            return
                        }
                    }
                    switch outcome {
                    case .failure(let error):
                        let stillOwned = DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: resolvedCanonical, allowBlockingResolve: false)?.id == requestID
                        DocumentPositionStore.searchRequests.discard(for: fileURL, id: requestID, claimantID: self.coordinatorClaimantID, canonicalPath: resolvedCanonical, allowBlockingResolve: false)
                        if self.trackedPendingSearchID == requestID {
                            self.clearTrackedPendingSearch(discardPendingRequest: false)
                        }
                        guard stillOwned else { return }
                        self.showFailure(.search, error: error, recoveryTitle: "Find...", recovery: { [weak self, weak webView] in
                            guard let self, let webView else { return }
                            self.showSearchExplicitly(in: webView)
                        }, noticeGroupKey: Self.findNoticeGroupKey)
                        return
                    case .success(let closed) where (closed as? Bool) == true:
                        break
                    case .success:
                        let stillOwned = DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: resolvedCanonical, allowBlockingResolve: false)?.id == requestID
                        DocumentPositionStore.searchRequests.discard(for: fileURL, id: requestID, claimantID: self.coordinatorClaimantID, canonicalPath: resolvedCanonical, allowBlockingResolve: false)
                        if self.trackedPendingSearchID == requestID {
                            self.clearTrackedPendingSearch(discardPendingRequest: false)
                        }
                        guard stillOwned else { return }
                        self.showFailure(.search, error: nil, recoveryTitle: "Find...", recovery: { [weak self, weak webView] in
                            guard let self, let webView else { return }
                            self.showSearchExplicitly(in: webView)
                        }, noticeGroupKey: Self.findNoticeGroupKey)
                        return
                    }
                    guard let live = DocumentPositionStore.searchRequests.peek(for: fileURL, canonicalPath: resolvedCanonical, allowBlockingResolve: false), live.id == requestID else { return }
                    self.attemptPendingSearch(
                        in: webView,
                        for: fileURL,
                        requestID: requestID,
                        canonicalPath: resolvedCanonical,
                        allowRetry: false,
                        evaluator: evaluator,
                        waitEvaluator: waitEvaluator
                    )
                }
                let waitDeadline = max(0.05, self.searchOverlayWaitTimeoutForTesting ?? 65.0)
                let waitWork = DispatchWorkItem {
                    finishOverlayWait(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                }
                waitTimeoutWork = waitWork
                DispatchQueue.main.asyncAfter(deadline: .now() + waitDeadline, execute: waitWork)
                runWait(waitJS) { outcome in
                    if Thread.isMainThread {
                        finishOverlayWait(outcome)
                    } else {
                        DispatchQueue.main.async { finishOverlayWait(outcome) }
                    }
                }
            }
            let evalDeadline = max(0.05, searchEvaluationTimeoutForTesting ?? 15.0)
            let evalWork = DispatchWorkItem {
                finishPendingEval(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            }
            evalTimeoutWork = evalWork
            DispatchQueue.main.asyncAfter(deadline: .now() + evalDeadline, execute: evalWork)
            runEval("typeof window.showSearch === 'function' ? window.showSearch() : false;") { value, error in
                if Thread.isMainThread {
                    finishPendingEval(value, error)
                } else {
                    DispatchQueue.main.async { finishPendingEval(value, error) }
                }
            }
        }

        private var pendingToggleSearchWhileLoading = false
        private var pendingToggleSearchURL: URL?
        /// Window- and URL-scoped explicit Find replay queued when a missing-heading notice's
        /// Find button triggers a reload after renderer loss (H-10).
        private var pendingFindAfterReload: (fileURL: URL, missingTargetNoticeGroupKey: String)?
        internal var hasPendingToggleSearchWhileLoadingForTesting: Bool { pendingToggleSearchWhileLoading }
        internal var hasPendingFindAfterReloadForTesting: Bool { pendingFindAfterReload != nil }
        internal var toggleSearchEvaluatorForTesting: ((String, @escaping (Any?, Error?) -> Void) -> Void)?

        @objc private func handleToggleSearchNotification(_ note: Notification) {
            guard matchesCommandTarget(note) else { return }
            handleToggleSearch()
        }

        @objc func handleToggleSearch() {
            guard let webView = currentWebView else { return }
            runToggleSearch(in: webView, evaluator: toggleSearchEvaluatorForTesting)
        }

        /// Executes `window.toggleSearchWithStatus()` (with fallback to `window.toggleSearch()`),
        /// queuing one window-scoped Find request while loading, routing `'blocked'` (overlay open)
        /// into the bounded explicit-open wait, preserving intentional `'closed'`, retiring stale
        /// Find notices on `'opened'`, and surfacing `.search` recovery on error/missing bridge (H9-45, H34-09, H35-09, H-09).
        internal func runToggleSearch(
            in webView: WKWebView,
            evaluator: ((String, @escaping (Any?, Error?) -> Void) -> Void)? = nil
        ) {
            let capturedURL = currentFileURL
            if !isWebViewLoaded && evaluator == nil {
                pendingToggleSearchWhileLoading = true
                pendingToggleSearchURL = capturedURL
                return
            }
            let capturedScope = errorRegistry.scope
            let runEval: (String, @escaping (Any?, Error?) -> Void) -> Void = evaluator ?? { js, cb in
                webView.evaluateJavaScript(js, completionHandler: cb)
            }
            let script = "typeof window.toggleSearchWithStatus === 'function' ? window.toggleSearchWithStatus() : (typeof window.toggleSearch === 'function' ? (window.toggleSearch() ? 'opened' : 'closed') : 'missing');"
            runEval(script) { [weak self, weak webView] value, error in
                guard let self else { return }
                guard (self.currentWebView === webView || evaluator != nil),
                      self.currentFileURL == capturedURL,
                      self.errorRegistry.scope == capturedScope else { return }
                if let error {
                    let nsError = error as NSError
                    os_log("Failed to toggle search (domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                    self.showFailure(.search, error: error, recoveryTitle: "Find...", recovery: { [weak self] in
                        self?.handleToggleSearch()
                    }, noticeGroupKey: Self.findNoticeGroupKey)
                    return
                }
                if let state = value as? String {
                    switch state {
                    case "opened":
                        if let webView { self.retireFindNotices(in: webView) }
                    case "blocked":
                        // H-09: An overlay (Help sheet / Diagram Focus) blocked opening Find;
                        // route through the existing bounded overlay-wait explicit-open path.
                        if let webView {
                            self.showSearchExplicitly(in: webView)
                        }
                    case "closed":
                        break
                    case "missing":
                        if !self.isWebViewLoaded {
                            self.pendingToggleSearchWhileLoading = true
                            self.pendingToggleSearchURL = capturedURL
                        } else {
                            self.showFailure(.search, error: nil, recoveryTitle: "Find...", recovery: { [weak self] in
                                self?.handleToggleSearch()
                            }, noticeGroupKey: Self.findNoticeGroupKey)
                        }
                    default:
                        break
                    }
                    return
                }
                if (value as? Bool) == true, let webView {
                    self.retireFindNotices(in: webView)
                }
            }
        }

        private func flushPendingToggleSearchIfReady(in webView: WKWebView) {
            guard pendingToggleSearchWhileLoading,
                  pendingToggleSearchURL == currentFileURL,
                  isWebViewLoaded,
                  currentWebView === webView else { return }
            pendingToggleSearchWhileLoading = false
            pendingToggleSearchURL = nil
            runToggleSearch(in: webView, evaluator: toggleSearchEvaluatorForTesting)
        }

        @objc private func handleToggleHelpNotification(_ note: Notification) {
            guard matchesCommandTarget(note) else { return }
            performToggleHelp(requireKeyWindow: false)
        }

        @objc func handleToggleHelp() {
            performToggleHelp(requireKeyWindow: true)
        }

        internal func triggerToggleHelpForTesting() {
            performToggleHelp(requireKeyWindow: false)
        }

        private func performToggleHelp(requireKeyWindow: Bool) {
            guard let webView = currentWebView else { return }
            if requireKeyWindow {
                guard webView.window?.isKeyWindow == true else { return }
            }
            let capturedScope = errorRegistry.scope
            let capturedURL = currentFileURL
            let evaluator: (String, @escaping (Any?, Error?) -> Void) -> Void = helpJavaScriptEvaluatorForTesting ?? { js, cb in
                webView.evaluateJavaScript(js, completionHandler: cb)
            }
            // Check explicit boolean return & evaluation errors from `window.toggleHelp()` and offer
            // the online FluxMarkdown Help page when the in-window overlay fails (H10-10).
            evaluator("Boolean(window.toggleHelp && window.toggleHelp());") { [weak self, weak webView] result, error in
                guard let self, let webView else { return }
                let succeeded = (error == nil) && ((result as? Bool) == true)
                guard !succeeded else { return }
                guard (self.currentWebView === webView || self.helpJavaScriptEvaluatorForTesting != nil),
                      self.currentFileURL == capturedURL,
                      self.errorRegistry.scope == capturedScope else { return }
                let incident = ErrorFeedback.capture(.renderer, error: error, reason: .operationFailed, stage: "help-open", useCachedPreferences: true)
                let helpURL = URL(string: "https://github.com/xykong/flux-markdown/blob/master/docs/user/HELP.md")!
                IncidentNotice.attach(
                    to: webView,
                    incident: incident,
                    guidance: ErrorFeedback.text("The in-window help shortcut sheet could not be opened. Open the online FluxMarkdown Help page instead."),
                    recoveryTitle: "FluxMarkdown Help",
                    recovery: {
                        if !NSWorkspace.shared.open(helpURL) {
                            let browserIncident = ErrorFeedback.capture(.browser, stage: "help-open", useCachedPreferences: true)
                            ErrorFeedback.present(browserIncident, recoveryTitle: "Copy Link", recovery: {
                                SafePasteboard.copyLinkWithAlertFallback(helpURL.absoluteString)
                            })
                        }
                    }
                )
            }
        }

        @objc private func handleZoomInNotification(_ note: Notification) {
            guard matchesCommandTarget(note) else { return }
            currentWebView?.stepReadingZoom(0.1)
        }

        @objc func handleZoomIn() {
            guard matchesCommandTarget(nil) else { return }
            currentWebView?.stepReadingZoom(0.1)
        }

        @objc private func handleZoomOutNotification(_ note: Notification) {
            guard matchesCommandTarget(note) else { return }
            currentWebView?.stepReadingZoom(-0.1)
        }

        @objc func handleZoomOut() {
            guard matchesCommandTarget(nil) else { return }
            currentWebView?.stepReadingZoom(-0.1)
        }

        @objc private func handleResetZoomNotification(_ note: Notification) {
            guard matchesCommandTarget(note) else { return }
            performResetZoom()
        }

        @objc func handleResetZoom() {
            guard matchesCommandTarget(nil) else { return }
            performResetZoom()
        }

        private func performResetZoom() {
            guard let webView = currentWebView,
                  let window = webView.window else { return }
            webView.stepReadingZoom { [weak self, weak window] succeeded in
                guard let self, let window, succeeded else { return }
                NotificationCenter.default.post(name: .resetZoomCompleted, object: window)
                os_log("🔵 readingZoom reset to 1.0", log: self.logger, type: .debug)
            }
        }

        @objc private func handleReloadFileNotification(_ note: Notification) {
            guard matchesCommandTarget(note) else { return }
            performReloadFile()
        }

        @objc func handleReloadFile() {
            guard matchesCommandTarget(nil) else { return }
            performReloadFile()
        }

        private func performReloadFile() {
            guard let webView = currentWebView,
                  let window = webView.window,
                  let url = currentFileURL else { return }
            os_log("🔄 Manual reload triggered: %{private}@", log: logger, type: .default, url.lastPathComponent)
            webView.evaluateJavaScript("window.clearDiffMarks && window.clearDiffMarks();", completionHandler: nil)
            reloadFromDisk(url: url, force: true) { [weak window] outcome in
                // nil indicates a superseded reload; avoid flashing a false failure toast after a newer reload took over.
                guard let window, let succeeded = outcome else { return }
                NotificationCenter.default.post(name: succeeded ? .reloadFileSucceeded : .reloadFileFailed, object: window)
            }
        }

        @objc private func handleOpenInExternalEditorNotification(_ note: Notification) {
            guard matchesCommandTarget(note) else { return }
            performOpenInExternalEditor()
        }

        @objc func handleOpenInExternalEditor() {
            guard currentWebView != nil,
                  currentFileURL != nil else { return }
            performOpenInExternalEditor()
        }

        /// Launches the external editor with a monotonic operation token, bounded deadline, and
        /// stale-attempt suppression so repeated clicks or hung `/usr/bin/open` processes never
        /// display obsolete alerts or stall silently (H22-18).
        internal func performOpenInExternalEditor() {
            guard currentWebView != nil,
                  let url = currentFileURL else { return }
            activeExternalEditorCancel?()
            activeExternalEditorCancel = nil
            externalEditorAttemptSequence &+= 1
            let attemptSeq = externalEditorAttemptSequence
            // R42 Host F-16: Bind external editor launch completion/timeout to document identity
            // (`documentURLIdentityGeneration`) and URL rather than renderer `errorRegistry.scope`,
            // so switching Preview <-> Source on the same document does not hide a failed launch.
            let capturedDocIdentityGen = documentURLIdentityGeneration
            var settled = false
            var timeoutWork: DispatchWorkItem?

            let finishLaunch: (Int32, Error?) -> Void = { [weak self] status, error in
                guard !settled else { return }
                settled = true
                timeoutWork?.cancel()
                timeoutWork = nil
                guard let self else { return }
                if self.externalEditorAttemptSequence == attemptSeq {
                    self.activeExternalEditorCancel = nil
                }
                guard self.externalEditorAttemptSequence == attemptSeq,
                      self.documentURLIdentityGeneration == capturedDocIdentityGen,
                      self.currentFileURL == url,
                      self.currentWebView != nil else { return }
                guard error != nil || status != 0 else { return }
                // Preserve nonzero external-editor exit status in a dedicated safe error domain so
                // feedback incidents record the exit code distinctly from launch/POSIX errors (H24-37).
                let resolvedError: Error = error ?? NSError(
                    domain: "com.xykong.Markdown.ExternalEditor",
                    code: Int(status)
                )
                let nsErr = resolvedError as NSError
                os_log("External editor launch failed (status=%d domain=%{public}@ code=%ld)", log: self.logger, type: .error, status, nsErr.domain, nsErr.code)
                self.showFailure(
                    .link,
                    guidance: "Could not open this document in an external editor. Reveal it in Finder to choose an editor manually.",
                    error: resolvedError,
                    stage: "external-editor",
                    recoveryTitle: "Reveal in Finder",
                    recovery: { DocumentFinderReveal.revealWithFeedback(url) }
                )
            }

            let timeoutSeconds = max(0.05, externalEditorTimeoutForTesting ?? 10.0)
            let work = DispatchWorkItem { [weak self] in
                if self?.externalEditorAttemptSequence == attemptSeq {
                    self?.activeExternalEditorCancel?()
                    self?.activeExternalEditorCancel = nil
                }
                finishLaunch(-1, NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            }
            timeoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: work)

            if let runner = externalEditorRunnerForTesting {
                activeExternalEditorCancel = runner(url) { status, error in
                    DispatchQueue.main.async { finishLaunch(status, error) }
                }
                return
            }

            let task = Process()
            task.launchPath = "/usr/bin/open"
            task.arguments = ["-t", url.path]
            task.terminationHandler = { process in
                DispatchQueue.main.async {
                    finishLaunch(process.terminationStatus, nil)
                }
            }
            activeExternalEditorCancel = {
                if task.isRunning { task.terminate() }
            }
            do {
                try task.run()
            } catch {
                finishLaunch(-1, error)
            }
        }

        @objc private func handleExportHTMLNotification(_ note: Notification) {
            guard matchesCommandTarget(note) else { return }
            performExportHTML(requireKeyWindow: false)
        }

        @objc func handleExportHTML() {
            performExportHTML(requireKeyWindow: false)
        }

        internal func triggerExportHTMLForTesting() {
            performExportHTML(requireKeyWindow: false)
        }

        private func performExportHTML(requireKeyWindow: Bool) {
            guard let webView = currentWebView,
                  let win = webView.window else { return }
            if requireKeyWindow {
                guard matchesCommandTarget(nil) else { return }
            }
            // Allocate export attempt sequence AT COMMAND ENTRY so preflight failures outrank
            // any older in-flight export that completes later (H24-31).
            nextExportAttemptSequence &+= 1
            let exportAttemptSeq = nextExportAttemptSequence
            // Distinguish terminal theme sync failure from transient in-flight work so users get
            // an executable Reload Preview recovery instead of a dead Export Again loop (H18-16).
            if themeSyncFailed && !hasInFlightThemeUpdate {
                showFailure(
                    .exportHTML,
                    guidance: "Theme update failed before export. Reload the preview, then export again.",
                    recoveryTitle: "Reload Preview",
                    recovery: { [weak self] in self?.retryPreview() },
                    attemptSequence: exportAttemptSeq
                )
                return
            }
            // H33-12: Check bounded HTML assembly worker admission BEFORE capturing another
            // rendered HTML package from WebKit so timed-out/blocked disk reads cannot grow memory
            // across retries or windows.
            if htmlExportProviderForTesting == nil,
               !BoundedHTMLAssemblyCoordinator.shared.canAdmitCapture(for: ObjectIdentifier(self)) {
                showFailure(
                    .exportHTML,
                    guidance: "Another HTML export is still waiting on local image files. Wait for it to finish, then try again.",
                    error: NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY)),
                    recoveryTitle: "Try Again",
                    recovery: { [weak self] in self?.performExportHTML(requireKeyWindow: false) },
                    attemptSequence: exportAttemptSeq
                )
                return
            }
            starReminder?.cancelOpportunity()
            clearPendingHTMLSavePresentation()
            activeHTMLPrepareTimeoutWorkItem?.cancel()
            activeHTMLPrepareTimeoutWorkItem = nil
            activeHTMLPrepareAttemptToken?.cancel()
            let attemptToken = ExportAttemptCancellationToken()
            activeHTMLPrepareAttemptToken = attemptToken
            currentHTMLPrepareID &+= 1
            let prepareID = currentHTMLPrepareID
            let exportScope = errorRegistry.scope
            let exportFileURL = currentFileURL
            let exportNativeGen = requestedNativeGeneration
            let exportReadGen = requestedReadGeneration
            let exportThemeSeq = themeUpdateSequence
            let defaultFilename = defaultExportFilename(extension: "html")
            // R43 Host F-11: Capture consistent settings & uiLanguage from the same cached snapshot.
            let capturedPrefs = Self.captureConsistentExportPreferences()
            let frozenSettings = capturedPrefs.settings
            let frozenUILanguage = capturedPrefs.uiLanguage
            let htmlSettleLock = NSLock()
            var htmlSettled = false
            var htmlTimeoutWorkItem: DispatchWorkItem?
            func claimHTMLSettlement() -> Bool {
                htmlSettleLock.lock()
                defer { htmlSettleLock.unlock() }
                guard !htmlSettled else { return false }
                htmlSettled = true
                let t = htmlTimeoutWorkItem
                htmlTimeoutWorkItem = nil
                t?.cancel()
                return true
            }
            // Arm a native host deadline for HTML export preparation so a stalled WebKit callback
            // surfaces `export-timeout` with recovery, cancels obsolete assembly, and ignores any late completion (H12-19, H19-15).
            let htmlTimeoutSeconds = htmlPrepareTimeoutForTesting ?? 25.0
            let timeoutItem = DispatchWorkItem { [weak self, weak webView] in
                guard claimHTMLSettlement() else { return }
                attemptToken.cancel()
                guard let self else { return }
                self.activeHTMLPrepareTimeoutWorkItem = nil
                if self.activeHTMLPrepareAttemptToken === attemptToken {
                    self.activeHTMLPrepareAttemptToken = nil
                }
                guard let webView, self.currentWebView === webView,
                      self.currentFileURL == exportFileURL,
                      self.currentHTMLPrepareID == prepareID else { return }
                self.currentHTMLPrepareID &+= 1
                self.showExportBlockerFailure(.exportHTML, blocker: .renderer, stage: "export-timeout", scope: exportScope, attemptSequence: exportAttemptSeq)
            }
            htmlSettleLock.lock()
            htmlTimeoutWorkItem = timeoutItem
            htmlSettleLock.unlock()
            activeHTMLPrepareTimeoutWorkItem = timeoutItem
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, htmlTimeoutSeconds), execute: timeoutItem)

            let runExport: (@escaping (Result<String, RendererExportFailure>) -> Void) -> Void = htmlExportProviderForTesting ?? { cb in
                self.exportHTML(webView: webView, expectedScope: exportScope, attemptToken: attemptToken, completion: cb)
            }
            runExport { [weak self, weak win, weak webView] result in
                guard claimHTMLSettlement() else { return }
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.activeHTMLPrepareTimeoutWorkItem === timeoutItem {
                        self.activeHTMLPrepareTimeoutWorkItem = nil
                    }
                    guard let webView, self.currentWebView === webView,
                          self.currentFileURL == exportFileURL,
                          self.currentHTMLPrepareID == prepareID else { return }
                    let htmlString: String
                    switch result {
                    case .success(let html):
                        guard self.errorRegistry.scope == exportScope,
                              self.requestedNativeGeneration == exportNativeGen,
                              self.lastCommittedNativeGeneration == exportNativeGen,
                              self.requestedReadGeneration == exportReadGen,
                              self.themeUpdateSequence == exportThemeSeq,
                              !self.hasPendingThemeUpdate,
                              !self.isFileReadInFlight,
                              !self.pendingReloadWhileReading,
                              self.deferredRenderAfterPDFExport == nil else {
                            self.showFailure(.exportHTML, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportHTML() }, attemptSequence: exportAttemptSeq)
                            return
                        }
                        htmlString = html
                    case .failure(.mathematics):
                        self.showExportBlockerFailure(.exportHTML, blocker: .math, scope: exportScope, attemptSequence: exportAttemptSeq)
                        return
                    case .failure(.diagram(let engine)):
                        self.showExportBlockerFailure(.exportHTML, blocker: DiagramBlockerEngine.failureKind(for: engine), stage: "export-diagram", scope: exportScope, attemptSequence: exportAttemptSeq)
                        return
                    case .failure(.image(let details)):
                        self.showExportBlockerFailure(.exportHTML, blocker: .images, imageDetails: details, stage: "export-image", scope: exportScope, attemptSequence: exportAttemptSeq)
                        return
                    case .failure(.timeout):
                        self.showExportBlockerFailure(.exportHTML, blocker: .renderer, stage: "export-timeout", scope: exportScope, attemptSequence: exportAttemptSeq)
                        return
                    case .failure(.themeSyncFailed):
                        self.showFailure(
                            .exportHTML,
                            guidance: "Theme update failed before export. Reload the preview, then export again.",
                            recoveryTitle: "Reload Preview",
                            recovery: { [weak self] in self?.retryPreview() },
                            attemptSequence: exportAttemptSeq
                        )
                        return
                    case .failure(.documentChanged):
                        self.showFailure(.exportHTML, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportHTML() }, attemptSequence: exportAttemptSeq)
                        return
                    case .failure(.renderFailed):
                        let reloadTitle = self.currentFileURL != nil ? "Reload" : "Reload Preview"
                        self.showFailure(.renderer, recoveryTitle: reloadTitle, recovery: { [weak self] in self?.reloadOrRetryCurrentDocument() }, attemptSequence: exportAttemptSeq)
                        return
                    case .failure(.budgetExceeded):
                        self.showFailure(
                            .exportHTML,
                            guidance: "HTML export exceeded the 64 MB size limit. Export as PDF instead, or reduce embedded image sizes.",
                            error: CocoaError(.fileReadTooLarge),
                            recoveryTitle: "Export as PDF…",
                            recovery: { [weak self] in self?.handleExportPDF() },
                            attemptSequence: exportAttemptSeq
                        )
                        return
                    case .failure(.resourceModified):
                        let reloadTitle = self.currentFileURL != nil ? "Reload" : "Reload Preview"
                        self.showFailure(
                            .exportHTML,
                            guidance: "Images changed while preparing the HTML export. Reload the document and try exporting again.",
                            error: CocoaError(.fileReadCorruptFile),
                            recoveryTitle: reloadTitle,
                            recovery: { [weak self] in self?.reloadOrRetryCurrentDocument() },
                            attemptSequence: exportAttemptSeq
                        )
                        return
                    case .failure(.missingResource):
                        self.showExportBlockerFailure(.exportHTML, blocker: .images, stage: "export-image", scope: exportScope, attemptSequence: exportAttemptSeq)
                        return
                    case .failure(.frontmatterTruncated):
                        let title = self.currentFileURL != nil ? "Open in Editor" : "Save As…"
                        self.showFailure(
                            .exportHTML,
                            guidance: "YAML front matter is too large to export completely. Open the source to reduce it before exporting.",
                            recoveryTitle: title,
                            recovery: { [weak self] in
                                guard let self else { return }
                                if self.currentFileURL != nil { self.handleOpenInExternalEditor() }
                                else { self.saveUntitledDocument() }
                            },
                            attemptSequence: exportAttemptSeq
                        )
                        return
                    case .failure(.other(let error)):
                        self.showFailure(.exportHTML, error: error, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportHTML() }, attemptSequence: exportAttemptSeq)
                        return
                    }
                    let presentation = PendingHTMLSavePresentation(
                        htmlString: htmlString,
                        exportScope: exportScope,
                        exportFileURL: exportFileURL,
                        exportNativeGen: exportNativeGen,
                        exportReadGen: exportReadGen,
                        exportThemeSeq: exportThemeSeq,
                        attemptSequence: exportAttemptSeq,
                        frozenSettings: frozenSettings,
                        frozenUILanguage: frozenUILanguage,
                        webView: webView,
                        window: win ?? webView.window,
                        defaultFilename: defaultFilename
                    )
                    // Do not silently drop an already-requested HTML export when the source window is
                    // temporarily hidden/miniaturized; defer save panel until it returns (H8-05).
                    self.presentOrDeferHTMLSavePanel(presentation)
                }
            }
        }

        private func presentOrDeferHTMLSavePanel(_ presentation: PendingHTMLSavePresentation) {
            guard let window = presentation.window ?? presentation.webView?.window else {
                showFailure(.exportHTML, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportHTML() }, attemptSequence: presentation.attemptSequence)
                return
            }
            if window.isVisible {
                presentHTMLSavePanelNow(presentation)
                return
            }
            // Always unregister any prior visibility observer set before storing a replacement presentation (H11-13).
            clearPendingHTMLSavePresentation()
            pendingHTMLSavePresentation = presentation
            let center = NotificationCenter.default
            let resumeIfVisible: (Notification) -> Void = { [weak self] _ in
                guard let self, let pending = self.pendingHTMLSavePresentation else { return }
                guard let win = pending.window ?? pending.webView?.window else {
                    self.clearPendingHTMLSavePresentation()
                    return
                }
                guard win.isVisible else { return }
                self.clearPendingHTMLSavePresentation()
                self.presentHTMLSavePanelNow(pending)
            }
            htmlVisibilityObservers = [
                center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main, using: resumeIfVisible),
                center.addObserver(forName: NSWindow.didExposeNotification, object: window, queue: .main, using: resumeIfVisible),
                center.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main, using: resumeIfVisible),
                center.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main, using: resumeIfVisible),
                center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    self?.clearPendingHTMLSavePresentation()
                },
            ]
        }

        /// Shared native disclosure for window HTML/PDF exports when the active TSV document is
        /// truncated or its completeness could not be verified (H24-35).
        internal func setCommittedTSVCompletenessForTesting(_ status: CLIErrorGuidance.TSVCompletenessStatus) {
            if currentFileURL == nil {
                currentFileURL = URL(fileURLWithPath: "/tmp/test.tsv")
            }
            lastCommittedTSVCompleteness = status
        }

        internal func confirmTSVPartialExportForTesting(kind: FailureKind) -> (proceed: Bool, panelMessage: String?) {
            confirmTSVPartialExportIfNeeded(kind: kind)
        }

        private func confirmTSVPartialExportIfNeeded(kind: FailureKind) -> (proceed: Bool, panelMessage: String?) {
            let isTSV = (currentFileURL?.pathExtension.lowercased() == "tsv") || (diskIsTruncated ?? modelIsTruncated)
            guard isTSV else { return (true, nil) }
            let effectiveStatus: CLIErrorGuidance.TSVCompletenessStatus
            if diskIsTruncated ?? modelIsTruncated {
                effectiveStatus = .limited
            } else {
                effectiveStatus = lastCommittedTSVCompleteness
            }
            guard effectiveStatus != .complete else { return (true, nil) }
            let noticeText = effectiveStatus == .limited
                ? ErrorFeedback.text("This TSV export is a limited preview (row, cell, or 500 KB limit reached); some rows or cells will be omitted.")
                : ErrorFeedback.text("TSV completeness could not be verified; some rows or cells may be omitted from this export.")
            if let hook = tsvPartialExportConfirmationForTesting {
                return (hook(effectiveStatus, kind), noticeText)
            }
            if !FeedbackPanelStyle.isRunningUnderXCTest {
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = ErrorFeedback.text("Export Limited TSV Preview?")
                alert.informativeText = noticeText
                alert.addButton(withTitle: ErrorFeedback.text("Export Limited Preview…"))
                alert.addButton(withTitle: ErrorFeedback.text("Cancel"))
                guard alert.runModal() == .alertFirstButtonReturn else {
                    return (false, noticeText)
                }
            }
            return (true, noticeText)
        }

        private func presentHTMLSavePanelNow(_ presentation: PendingHTMLSavePresentation) {
            guard let webView = presentation.webView,
                  self.currentWebView === webView,
                  self.currentFileURL == presentation.exportFileURL,
                  self.errorRegistry.scope == presentation.exportScope,
                  self.requestedNativeGeneration == presentation.exportNativeGen,
                  self.lastCommittedNativeGeneration == presentation.exportNativeGen,
                  self.requestedReadGeneration == presentation.exportReadGen,
                  self.themeUpdateSequence == presentation.exportThemeSeq,
                  !self.hasPendingThemeUpdate,
                  !self.isFileReadInFlight,
                  !self.pendingReloadWhileReading,
                  self.deferredRenderAfterPDFExport == nil else {
                self.showFailure(.exportHTML, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportHTML() }, attemptSequence: presentation.attemptSequence)
                return
            }
            let tsvDisclosure = confirmTSVPartialExportIfNeeded(kind: .exportHTML)
            guard tsvDisclosure.proceed else { return }
            let chooseDestination: (@escaping (URL?) -> Void) -> Void
            if let testProvider = htmlSavePanelProviderForTesting {
                chooseDestination = { completion in testProvider(presentation.defaultFilename, completion) }
            } else {
                chooseDestination = { completion in
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.html]
                    panel.nameFieldStringValue = presentation.defaultFilename
                    if let msg = tsvDisclosure.panelMessage {
                        panel.message = msg
                    }
                    panel.begin { response in
                        completion(response == .OK ? panel.url : nil)
                    }
                }
            }
            chooseDestination { [weak self] url in
                guard let self, let url else { return }
                // Recheck view, URL, scope, native generation, theme sequence & readiness, and read generation after the save panel
                // closes so a completed or queued theme change or reload cannot write stale HTML (H11, H9-09, H10-15).
                guard let webView = presentation.webView,
                      self.currentWebView === webView,
                      self.currentFileURL == presentation.exportFileURL,
                      self.errorRegistry.scope == presentation.exportScope,
                      self.requestedNativeGeneration == presentation.exportNativeGen,
                      self.lastCommittedNativeGeneration == presentation.exportNativeGen,
                      self.requestedReadGeneration == presentation.exportReadGen,
                      self.themeUpdateSequence == presentation.exportThemeSeq,
                      !self.hasPendingThemeUpdate,
                      !self.isFileReadInFlight,
                      !self.pendingReloadWhileReading,
                      self.deferredRenderAfterPDFExport == nil else {
                    self.showFailure(.exportHTML, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportHTML() }, attemptSequence: presentation.attemptSequence)
                    return
                }
                self.writeFrozenHTMLSnapshot(
                    htmlString: presentation.htmlString,
                    to: url,
                    defaultFilename: presentation.defaultFilename,
                    frozenScope: presentation.exportScope,
                    frozenFileURL: presentation.exportFileURL,
                    frozenSettings: presentation.frozenSettings,
                    frozenUILanguage: presentation.frozenUILanguage,
                    attemptSequence: presentation.attemptSequence,
                    originWebView: webView
                )
            }
        }

        /// Standalone retry writer that owns the frozen HTML snapshot independently of coordinator
        /// lifetime so repeated write failures after teardown NEVER lose the frozen export (H9-13).
        /// Captures destination expectation at confirmation so an independent file created or
        /// modified before queued execution is never silently overwritten (H25-04).
        internal static func writeDetachedFrozenHTMLSnapshot(
            htmlString: String,
            to url: URL,
            defaultFilename: String,
            frozenScope: UUID,
            frozenSettings: [String: Any],
            frozenUILanguage: String? = nil,
            fileWriter: ((String, URL, @escaping (Result<Void, Error>) -> Void) -> Void)? = nil,
            beforeWriteHook: ((URL) -> Void)? = nil,
            savePanelProvider: ((String, @escaping (URL?) -> Void) -> Void)? = nil,
            replaceConfirmationProvider: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)? = nil
        ) {
            let expectedBytes = Data(htmlString.utf8)
            let resolvedFrozenLanguage = frozenUILanguage ?? (frozenSettings["uiLanguage"] as? String)
            let ticket = DestinationPublicationQueue.shared.reserveTicket(for: url)
            DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: url) { isSuperseded, expectation, selfPubRev, releaseQueue in
                if isSuperseded() {
                    releaseQueue(.superseded, nil)
                    return
                }
                let finishWrite: (Result<BoundedFileReader.FileRevisionSnapshot?, Error>) -> Void = { result in
                    switch result {
                    case .success(let rev):
                        releaseQueue(.succeeded, rev)
                    case .failure(let error):
                        releaseQueue(.failed, nil)
                        DispatchQueue.main.async {
                            let retryIncident = ErrorFeedback.capture(
                                .exportHTML,
                                error: error,
                                scope: frozenScope,
                                stage: "write-html",
                                useCachedPreferences: true,
                                frozenUILanguage: resolvedFrozenLanguage,
                                frozenSettings: frozenSettings
                            )
                            let retryOutgoing: () -> Void = {
                                let chooseRetryURL: (@escaping (URL?) -> Void) -> Void
                                if let savePanelProvider {
                                    chooseRetryURL = { cb in savePanelProvider(defaultFilename, cb) }
                                } else {
                                    chooseRetryURL = { cb in
                                        let panel = NSSavePanel()
                                        panel.allowedContentTypes = [.html]
                                        panel.nameFieldStringValue = defaultFilename
                                        panel.begin { response in
                                            cb(response == .OK ? panel.url : nil)
                                        }
                                    }
                                }
                                chooseRetryURL { dest in
                                    guard let dest else { return }
                                    Self.writeDetachedFrozenHTMLSnapshot(
                                        htmlString: htmlString,
                                        to: dest,
                                        defaultFilename: defaultFilename,
                                        frozenScope: frozenScope,
                                        frozenSettings: frozenSettings,
                                        frozenUILanguage: resolvedFrozenLanguage,
                                        fileWriter: fileWriter,
                                        beforeWriteHook: beforeWriteHook,
                                        savePanelProvider: savePanelProvider,
                                        replaceConfirmationProvider: replaceConfirmationProvider
                                    )
                                }
                            }
                            if let pubErr = error as? DestinationPublicationError,
                               let preservedURL = pubErr.preservedConflictFileURL {
                                // R43 Host F-01: Surface direct Save/Reveal Preserved Copy alongside
                                // outgoing snapshot retry without leaking local paths into reports.
                                let recovery = IncidentNotice.makePreservedConflictRecovery(
                                    preservedURL: preservedURL,
                                    isHidden: pubErr.isPreservedConflictHidden,
                                    defaultFilename: "Preserved-\(defaultFilename)",
                                    allowedFileTypes: ["html"],
                                    destinationProvider: FeedbackPanelStyle.isRunningUnderXCTest
                                        ? { Self.preservedConflictDestinationProviderForTesting?() }
                                        : Self.preservedConflictDestinationProviderForTesting,
                                    revealHandler: FeedbackPanelStyle.isRunningUnderXCTest
                                        ? { url in
                                            if let h = Self.preservedConflictRevealHandlerForTesting {
                                                h(url)
                                            } else {
                                                IncidentNotice.revealPreservedFileHandlerForTesting?(url)
                                            }
                                        }
                                        : Self.preservedConflictRevealHandlerForTesting
                                )
                                IncidentNotice.preservedConflictObserverForTesting?(
                                    preservedURL,
                                    pubErr.isPreservedConflictHidden,
                                    recovery.title,
                                    recovery.action
                                )
                                ErrorFeedback.present(
                                    retryIncident,
                                    guidance: recovery.guidance,
                                    recoveryTitle: recovery.title,
                                    recovery: recovery.action,
                                    secondaryRecoveryTitle: "Choose Another Folder",
                                    secondaryRecovery: retryOutgoing
                                )
                                return
                            }
                            ErrorFeedback.present(retryIncident, recoveryTitle: "Choose Another Folder", recovery: retryOutgoing)
                        }
                    }
                }
                let resolvedExp: DestinationExpectation
                if fileWriter == nil {
                    switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                        targetURL: url,
                        expectation: expectation,
                        selfPublishedRevision: selfPubRev,
                        hostWindow: nil,
                        confirmationProvider: replaceConfirmationProvider
                    ) {
                    case .success(let exp):
                        resolvedExp = exp
                    case .failure(let resolveError):
                        if (resolveError as? CocoaError)?.code == .userCancelled {
                            releaseQueue(.cancelled, nil)
                            return
                        }
                        finishWrite(.failure(resolveError))
                        return
                    }
                    if isSuperseded() {
                        releaseQueue(.superseded, nil)
                        return
                    }
                } else {
                    resolvedExp = expectation
                }
                if let fileWriter {
                    fileWriter(htmlString, url) { res in
                        switch res {
                        case .success:
                            finishWrite(.success(PrivateFileWriter.lstatRevision(at: url)))
                        case .failure(let err):
                            finishWrite(.failure(err))
                        }
                    }
                } else {
                    beforeWriteHook?(url)
                    // R45 Host F-06: Require verified publication revision or bounded exact-byte
                    // readback before treating detached HTML export as successful.
                    finishWrite(Result {
                        let rawRev = try PrivateFileWriter.writeAtomicWithExpectation(
                            expectedBytes,
                            to: url,
                            expectation: resolvedExp,
                            selfPublishedRevision: selfPubRev
                        )
                        guard let verifiedRev = PrivateFileWriter.verifyPublishedBytesAndRevision(
                            at: url,
                            expectedData: expectedBytes,
                            returnedRevision: rawRev
                        ) else {
                            throw DestinationPublicationError.destinationChanged
                        }
                        return verifiedRev
                    })
                }
            }
        }

        /// Optional hook invoked right before expectation-checked default HTML publication (H25-04).
        internal var beforeHTMLWriteHookForTesting: ((URL) -> Void)?
        /// Optional replacement confirmation providers for GUI HTML/PDF exports (H28-04).
        internal var htmlReplaceConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
        internal var pdfReplaceConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
        /// Optional test observer for deferred canonical reading-identity binding on uncached source renders (H28-06).
        internal var bindReadingIdentityEvaluatorForTesting: ((String, String, [String: Any]?) -> Void)?
        internal var isDOMMountedForTesting: Bool { isDOMMountedForCurrentURL }
        private var documentURLIdentityGeneration: UInt64 = 0 {
            didSet { syncActiveDocumentCanonicalLookupKey() }
        }

        /// Writes an already-validated HTML snapshot with frozen scope, settings, and snapshot-bound
        /// retry so a delayed write failure after reload, file switch, or teardown never attributes
        /// job A's error to a newer render B or drops recovery on subsequent failures (H8-07, H8-32, H9-13).
        /// Serialized per destination in confirmation order with destination expectation enforcement
        /// so independent files created or modified after confirmation are never overwritten (H10-16, H25-04, H28-04).
        internal func writeFrozenHTMLSnapshot(
            htmlString: String,
            to url: URL,
            defaultFilename: String,
            frozenScope: UUID,
            frozenFileURL: URL?,
            frozenSettings: [String: Any],
            frozenUILanguage: String? = nil,
            attemptSequence: UInt64,
            originWebView: WKWebView?
        ) {
            let writeLogger = self.logger
            let capturedFileWriter = htmlFileWriterForTesting
            let capturedBeforeHook = beforeHTMLWriteHookForTesting
            let capturedSavePanel = htmlSavePanelProviderForTesting
            let capturedReplaceConfirm = htmlReplaceConfirmationProviderForTesting
            let resolvedFrozenLanguage = frozenUILanguage ?? (frozenSettings["uiLanguage"] as? String)
            weak let hostWindow = originWebView?.window
            let expectedBytes = Data(htmlString.utf8)
            let ticket = DestinationPublicationQueue.shared.reserveTicket(for: url)
            DestinationPublicationQueue.shared.enqueueConfirmedWriteWithExpectation(ticket: ticket, to: url) { [weak self, weak originWebView, weak hostWindow] isSuperseded, expectation, selfPubRev, releaseQueue in
                if isSuperseded() {
                    releaseQueue(.superseded, nil)
                    return
                }
                let finishWrite: (Result<BoundedFileReader.FileRevisionSnapshot?, Error>) -> Void = { writeResult in
                    switch writeResult {
                    case .success(let rev): releaseQueue(.succeeded, rev)
                    case .failure: releaseQueue(.failed, nil)
                    }
                    DispatchQueue.main.async {
                        switch writeResult {
                        case .success:
                            os_log("Exported HTML to: %{private}@", log: writeLogger, type: .default, url.lastPathComponent)
                            if let self, self.currentWebView === originWebView, self.currentFileURL == frozenFileURL {
                                // Retire superseded HTML destination failure notices without removing newer failures (H8-07).
                                self.retireExportNotices(kind: .exportHTML, upToAttempt: attemptSequence)
                            }
                        case .failure(let error):
                            let nsError = error as NSError
                            os_log("Failed to write HTML (domain=%{public}@ code=%ld)", log: writeLogger, type: .error, nsError.domain, nsError.code)
                            let frozenIncident = ErrorFeedback.capture(
                                .exportHTML,
                                error: error,
                                scope: frozenScope,
                                stage: "write-html",
                                useCachedPreferences: true,
                                frozenUILanguage: resolvedFrozenLanguage,
                                frozenSettings: frozenSettings
                            )
                            // Retry explicitly writes the ALREADY-CAPTURED snapshot A rather than re-exporting B (H8-32, H9-13).
                            let retrySnapshot: () -> Void = { [weak self, weak originWebView] in
                                let chooseRetryURL: (@escaping (URL?) -> Void) -> Void
                                if let testProvider = self?.htmlSavePanelProviderForTesting ?? capturedSavePanel {
                                    chooseRetryURL = { cb in testProvider(defaultFilename, cb) }
                                } else {
                                    chooseRetryURL = { cb in
                                        let panel = NSSavePanel()
                                        panel.allowedContentTypes = [.html]
                                        panel.nameFieldStringValue = defaultFilename
                                        panel.begin { response in
                                            cb(response == .OK ? panel.url : nil)
                                        }
                                    }
                                }
                                chooseRetryURL { dest in
                                    guard let dest else { return }
                                    if let self {
                                        self.writeFrozenHTMLSnapshot(
                                            htmlString: htmlString,
                                            to: dest,
                                            defaultFilename: defaultFilename,
                                            frozenScope: frozenScope,
                                            frozenFileURL: frozenFileURL,
                                            frozenSettings: frozenSettings,
                                            frozenUILanguage: resolvedFrozenLanguage,
                                            attemptSequence: attemptSequence,
                                            originWebView: originWebView
                                        )
                                    } else {
                                        Self.writeDetachedFrozenHTMLSnapshot(
                                            htmlString: htmlString,
                                            to: dest,
                                            defaultFilename: defaultFilename,
                                            frozenScope: frozenScope,
                                            frozenSettings: frozenSettings,
                                            frozenUILanguage: resolvedFrozenLanguage,
                                            fileWriter: capturedFileWriter,
                                            beforeWriteHook: capturedBeforeHook,
                                            savePanelProvider: capturedSavePanel,
                                            replaceConfirmationProvider: capturedReplaceConfirm
                                        )
                                    }
                                }
                            }
                            if let pubErr = error as? DestinationPublicationError,
                               let preservedURL = pubErr.preservedConflictFileURL {
                                // R43 Host F-01, F-07 & R44 Host F-07: Track unresolved preserved
                                // conflicts independently of transient document notices so URL
                                // transitions, teardown, or notice eviction transfer the recovery
                                // handle cleanly instead of dropping it.
                                let conflictID = UUID()
                                weak var attachedNotice: IncidentNotice?
                                let isHidden = pubErr.isPreservedConflictHidden
                                let recovery = IncidentNotice.makePreservedConflictRecovery(
                                    preservedURL: preservedURL,
                                    isHidden: isHidden,
                                    defaultFilename: "Preserved-\(defaultFilename)",
                                    allowedFileTypes: ["html"],
                                    destinationProvider: FeedbackPanelStyle.isRunningUnderXCTest
                                        ? { Self.preservedConflictDestinationProviderForTesting?() }
                                        : Self.preservedConflictDestinationProviderForTesting,
                                    revealHandler: FeedbackPanelStyle.isRunningUnderXCTest
                                        ? { url in
                                            if let h = Self.preservedConflictRevealHandlerForTesting {
                                                h(url)
                                            } else {
                                                IncidentNotice.revealPreservedFileHandlerForTesting?(url)
                                            }
                                        }
                                        : Self.preservedConflictRevealHandlerForTesting,
                                    hostWindow: hostWindow,
                                    onOutcome: { [weak self] outcome in
                                        if case .success = outcome, isHidden {
                                            attachedNotice?.removeFromSuperview()
                                            Task { @MainActor in
                                                self?.resolvePendingPreservedConflict(id: conflictID)
                                                Self.detachedPreservedConflicts.removeAll { $0.id == conflictID }
                                            }
                                        }
                                    }
                                )
                                let record = PendingExportPreservedConflict(
                                    id: conflictID,
                                    kind: .exportHTML,
                                    originFileURL: frozenFileURL,
                                    attemptSequence: attemptSequence,
                                    incident: frozenIncident,
                                    preservedURL: preservedURL,
                                    isHidden: isHidden,
                                    guidance: recovery.guidance,
                                    recoveryTitle: recovery.title,
                                    recoveryAction: recovery.action,
                                    secondaryRecoveryTitle: "Choose Another Folder",
                                    secondaryRecoveryAction: retrySnapshot
                                )
                                IncidentNotice.preservedConflictObserverForTesting?(
                                    preservedURL,
                                    isHidden,
                                    recovery.title,
                                    recovery.action
                                )
                                if let self,
                                   let view = originWebView,
                                   self.currentWebView === view,
                                   self.currentFileURL == frozenFileURL,
                                   self.errorRegistry.scope == frozenScope {
                                    self.registerPendingPreservedConflict(record)
                                    let mounted = IncidentNotice.attach(
                                        to: view,
                                        incident: frozenIncident,
                                        guidance: recovery.guidance,
                                        recoveryTitle: recovery.title,
                                        recovery: recovery.action,
                                        dismissesOnRecovery: false,
                                        onDismiss: { [weak self] in
                                            self?.resolvePendingPreservedConflict(id: conflictID)
                                        },
                                        attemptSequence: attemptSequence,
                                        noticeGroupKey: "\(Self.preservedConflictNoticeGroupPrefix)\(conflictID.uuidString)"
                                    )
                                    attachedNotice = mounted
                                    mounted.addSecondaryActionButton(titleKey: "Choose Another Folder", action: retrySnapshot)
                                } else {
                                    Self.detachedPreservedConflicts.append(record)
                                    if let testPresenter = Self.detachedPreservedConflictPresenterForTesting {
                                        testPresenter(record)
                                    } else {
                                        ErrorFeedback.present(
                                            frozenIncident,
                                            guidance: recovery.guidance,
                                            recoveryTitle: recovery.title,
                                            recovery: recovery.action,
                                            secondaryRecoveryTitle: "Choose Another Folder",
                                            secondaryRecovery: retrySnapshot
                                        )
                                    }
                                }
                                return
                            }
                            if let self,
                               let view = originWebView,
                               self.currentWebView === view,
                               self.currentFileURL == frozenFileURL,
                               self.errorRegistry.scope == frozenScope {
                                // R44 Host F-11: Keep the frozen-snapshot retry notice mounted
                                // across save-panel cancellation; retire it only on successful write
                                // (`retireExportNotices`) or explicit user dismissal.
                                IncidentNotice.attach(
                                    to: view,
                                    incident: frozenIncident,
                                    recoveryTitle: "Choose Another Folder",
                                    recovery: retrySnapshot,
                                    dismissesOnRecovery: false,
                                    attemptSequence: attemptSequence
                                )
                            } else {
                                // Original render was reloaded, replaced, or torn down: deliver the frozen job A
                                // incident without attributing it to the newer render B or another document (H8-32).
                                ErrorFeedback.present(
                                    frozenIncident,
                                    recoveryTitle: "Choose Another Folder",
                                    recovery: retrySnapshot
                                )
                            }
                        }
                    }
                }
                let resolvedExp: DestinationExpectation
                if capturedFileWriter == nil {
                    switch DestinationPublicationQueue.shared.resolveEffectiveExpectationOffMain(
                        targetURL: url,
                        expectation: expectation,
                        selfPublishedRevision: selfPubRev,
                        hostWindow: hostWindow,
                        confirmationProvider: capturedReplaceConfirm
                    ) {
                    case .success(let exp):
                        resolvedExp = exp
                    case .failure(let resolveError):
                        if (resolveError as? CocoaError)?.code == .userCancelled {
                            releaseQueue(.cancelled, nil)
                            return
                        }
                        finishWrite(.failure(resolveError))
                        return
                    }
                    if isSuperseded() {
                        releaseQueue(.superseded, nil)
                        return
                    }
                } else {
                    resolvedExp = expectation
                }
                if let capturedFileWriter {
                    capturedFileWriter(htmlString, url) { res in
                        switch res {
                        case .success:
                            finishWrite(.success(PrivateFileWriter.lstatRevision(at: url)))
                        case .failure(let err):
                            finishWrite(.failure(err))
                        }
                    }
                } else {
                    capturedBeforeHook?(url)
                    // R45 Host F-06: Require verified publication revision or bounded exact-byte
                    // readback before retiring HTML failure notices or marking the ticket succeeded.
                    finishWrite(Result {
                        let rawRev = try PrivateFileWriter.writeAtomicWithExpectation(
                            expectedBytes,
                            to: url,
                            expectation: resolvedExp,
                            selfPublishedRevision: selfPubRev
                        )
                        guard let verifiedRev = PrivateFileWriter.verifyPublishedBytesAndRevision(
                            at: url,
                            expectedData: expectedBytes,
                            returnedRevision: rawRev
                        ) else {
                            throw DestinationPublicationError.destinationChanged
                        }
                        return verifiedRev
                    })
                }
            }
        }
        
        @objc private func handleExportPDFNotification(_ note: Notification) {
            guard matchesCommandTarget(note) else { return }
            performExportPDF(requireKeyWindow: false)
        }

        @objc func handleExportPDF() {
            performExportPDF(requireKeyWindow: false)
        }

        internal func triggerExportPDFForTesting() {
            performExportPDF(requireKeyWindow: false)
        }

        internal func performExportPDF(requireKeyWindow: Bool) {
            guard !isExportingPDF,
                  let webView = currentWebView,
                  webView.window != nil else { return }
            if requireKeyWindow {
                guard matchesCommandTarget(nil) else { return }
            }
            // Allocate PDF attempt sequence AT COMMAND ENTRY so preflight failures are never
            // dismissed by an older in-flight export completing later (H24-31).
            nextExportAttemptSequence &+= 1
            let pdfEntryAttemptSeq = nextExportAttemptSequence
            // Reject export before opening Save Panel when a terminal theme update failed so the
            // user gets Reload Preview instead of looping through destination selection (H18-16).
            if themeSyncFailed && !hasInFlightThemeUpdate {
                pendingDeferredPDFExportRequest = nil
                showFailure(
                    .exportPDF,
                    guidance: "Theme update failed before export. Reload the preview, then export again.",
                    recoveryTitle: "Reload Preview",
                    recovery: { [weak self] in self?.retryPreview() },
                    attemptSequence: pdfEntryAttemptSeq
                )
                return
            }

            // Preflight export readiness BEFORE presenting the save panel so users never choose a
            // destination for an uncommitted render that will fail on snapshot validation (H22-16).
            let exportReady = RenderExecutionPolicy.canExportCommittedRender(
                isWebViewLoaded: isWebViewLoaded,
                renderingPositionContent: renderingPositionContent,
                hasPendingRenderRequest: pendingRenderRequest != nil,
                requestedNativeGeneration: requestedNativeGeneration,
                lastCommittedNativeGeneration: lastCommittedNativeGeneration,
                isFileReadInFlight: isFileReadInFlight,
                hasPendingReloadWhileReading: pendingReloadWhileReading,
                hasDeferredRenderAfterPDFExport: deferredRenderAfterPDFExport != nil,
                hasPendingThemeUpdate: hasPendingThemeUpdate
            )
            if !exportReady {
                let workInFlight = renderingPositionContent
                    || pendingRenderRequest != nil
                    || isFileReadInFlight
                    || pendingReloadWhileReading
                    || deferredRenderAfterPDFExport != nil
                    || hasPendingThemeUpdate
                if isWebViewLoaded && workInFlight {
                    // Defer panel presentation until this exact document commits cleanly (H22-16).
                    pendingDeferredPDFExportRequest = (fileURL: currentFileURL, scope: errorRegistry.scope, requireKeyWindow: requireKeyWindow)
                } else {
                    pendingDeferredPDFExportRequest = nil
                    showFailure(
                        .exportPDF,
                        guidance: "The preview is not ready to export yet. Reload the preview, then try exporting again.",
                        recoveryTitle: "Reload Preview",
                        recovery: { [weak self] in self?.retryPreview() },
                        attemptSequence: pdfEntryAttemptSeq
                    )
                }
                return
            }
            pendingDeferredPDFExportRequest = nil

            let tsvDisclosure = confirmTSVPartialExportIfNeeded(kind: .exportPDF)
            guard tsvDisclosure.proceed else { return }

            starReminder?.cancelOpportunity()
            // Capture origin URL, scope, WebView, and render/read/theme counters at panel presentation
            // so a completed reload or document switch while the save panel is open cannot export a
            // different revision or document under the original filename (H12-04).
            let originSnapshot = PDFPanelOriginSnapshot(
                webView: webView,
                fileURL: currentFileURL,
                scope: errorRegistry.scope,
                nativeGen: requestedNativeGeneration,
                readGen: requestedReadGeneration,
                themeSeq: themeUpdateSequence,
                attemptSequence: pdfEntryAttemptSeq
            )
            // R41 F-10: Use cached baseFontSize so PDF setup never blocks on preference storage.
            let effectiveFontSize = appearancePreferences.cachedRenderPreferencesSnapshot().baseFontSize * webView.readingZoom
            let defaultFilename = defaultExportFilename(extension: "pdf")

            if let testProvider = pdfSavePanelProviderForTesting {
                testProvider(defaultFilename, effectiveFontSize) { [weak self] saveURL, chosenFontSize in
                    guard let self, let saveURL else { return }
                    self.exportPDF(webView: webView, to: saveURL, fontSize: chosenFontSize, expectedOrigin: originSnapshot)
                }
                return
            }

            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = defaultFilename
            if let msg = tsvDisclosure.panelMessage {
                panel.message = msg
            }
            if let fileURL = currentFileURL {
                panel.directoryURL = fileURL.deletingLastPathComponent()
            }

            let accessory = PDFFontSizeAccessoryView(initialFontSize: effectiveFontSize)
            panel.accessoryView = accessory.view

            panel.begin { [weak self] response in
                guard let self, response == .OK, let saveURL = panel.url else { return }
                self.exportPDF(webView: webView, to: saveURL, fontSize: accessory.fontSize, expectedOrigin: originSnapshot)
            }
        }

        private func resumeDeferredPDFExportIfReady() {
            guard let pending = pendingDeferredPDFExportRequest else { return }
            guard currentFileURL == pending.fileURL else {
                pendingDeferredPDFExportRequest = nil
                return
            }
            guard RenderExecutionPolicy.canExportCommittedRender(
                isWebViewLoaded: isWebViewLoaded,
                renderingPositionContent: renderingPositionContent,
                hasPendingRenderRequest: pendingRenderRequest != nil,
                requestedNativeGeneration: requestedNativeGeneration,
                lastCommittedNativeGeneration: lastCommittedNativeGeneration,
                isFileReadInFlight: isFileReadInFlight,
                hasPendingReloadWhileReading: pendingReloadWhileReading,
                hasDeferredRenderAfterPDFExport: deferredRenderAfterPDFExport != nil,
                hasPendingThemeUpdate: hasPendingThemeUpdate
            ) else { return }
            pendingDeferredPDFExportRequest = nil
            performExportPDF(requireKeyWindow: false)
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
                    let nsError = error as NSError
                    os_log("Contents side update failed (domain=%{public}@ code=%ld)", log: self?.logger ?? .default, type: .error, nsError.domain, nsError.code)
                }
            }
        }

        func updateDefaultCopyFormat(webView: WKWebView, format: DefaultCopyFormat) {
            guard lastDefaultCopyFormat != format else { return }
            lastDefaultCopyFormat = format
            guard isWebViewLoaded else { return }
            webView.evaluateJavaScript("window.setDefaultCopyFormat && window.setDefaultCopyFormat('\(format.rawValue)');", completionHandler: nil)
        }

        func updateNativeToolbarWidth(webView: WKWebView, width: Int) {
            guard lastNativeToolbarWidth != width else { return }
            lastNativeToolbarWidth = width
            guard isWebViewLoaded else { return }
            webView.evaluateJavaScript("window.setNativeToolbarWidth && window.setNativeToolbarWidth(\(width));", completionHandler: nil)
        }

        func teardown(webView: WKWebView) {
            // R45 Host F-07: Promote any unresolved preserved HTML/PDF conflict records before
            // dismantling the web view so closing the document transfers recovery once on main.
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    promotePendingPreservedConflictsToDetached()
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.promotePendingPreservedConflictsToDetached()
                }
            }
            // Advance renderVersion and cancel in-flight detached image analysis so closing a
            // document cancels scanning at the very next checkpoint and releases retained data (H7-09, H11-08, H22-08).
            invalidateInFlightRendererWork(retireStagedScope: true, invalidateMountedDOM: true)
            activeExternalEditorCancel?()
            activeExternalEditorCancel = nil
            lastAppliedThemeTarget = nil
            themeSyncFailed = false
            pendingDeferredPDFExportRequest = nil
            pendingToggleSearchWhileLoading = false
            pendingToggleSearchURL = nil
            pendingFindAfterReload = nil
            clearAllCanonicalLookupWaiters()
            clearActiveOverlayWait(discardPendingRequest: true)
            clearTrackedPendingSearch(discardPendingRequest: true)
            clearTrackedPendingPosition(discardPendingRequest: true)
            if let cancelPrepare = activePDFPrepareCancel {
                activePDFPrepareCancel = nil
                cancelPrepare.cancel(.teardown)
            }
            if let cancelPrint = activePDFPrintCancel {
                cancelPrint.cancel(.teardown)
            }
            activeHTMLPrepareAttemptToken?.cancel()
            activeHTMLPrepareAttemptToken = nil
            currentHTMLPrepareID &+= 1
            clearPendingHTMLSavePresentation()
            exportInvalidationVersion.next()
            stopFileMonitoring()
            usage.stop()
            cancelRendererTimeout()
            diagramExportBridge.cancelAll()
            (webView.configuration.urlSchemeHandler(forURLScheme: "local-md") as? LocalSchemeHandler)?.invalidateResources()
            if let inFlight = inFlightDiskReload {
                inFlightDiskReload = nil
                for cb in inFlight.completions { cb(nil) }
            }
            if let pending = pendingRenderRequest {
                pendingRenderRequest = nil
                for cb in pending.reloadCompletions { cb(nil) }
            }
            if let deferred = deferredRenderAfterPDFExport {
                deferredRenderAfterPDFExport = nil
                for cb in deferred.reloadCompletions { cb(nil) }
            }
            effectiveAppearanceObservation?.invalidate()
            effectiveAppearanceObservation = nil
            observedAppearanceWebView = nil
            if let obs = systemAppearanceNotificationObserver {
                DistributedNotificationCenter.default().removeObserver(obs)
                systemAppearanceNotificationObserver = nil
            }
            webView.navigationDelegate = nil
            WebRendererHost.removeMessageHandlers(from: webView.configuration.userContentController, names: WebRendererHost.appMessageHandlers)
            NotificationCenter.default.removeObserver(self)
            currentWebView = nil
        }

        func render(webView: WKWebView, content: String, fileURL: URL?, viewMode: ViewMode, appearanceMode: AppearanceMode, baseFontSize: Double, enableMermaid: Bool, enableKatex: Bool, enableEmoji: Bool, enableTypst: Bool, codeHighlightTheme: String, collapseBlockquotesByDefault: Bool, showLineNumbers: Bool = false, showCopyButtons: Bool = true, nativeToolbarWidth: Int = 296) {
            let content = contentState.resolve(modelText: content, fileURL: fileURL)
            requestedViewMode = viewMode
            requestedAppearanceMode = appearanceMode
            requestedBaseFontSize = baseFontSize
            requestedEnableMermaid = enableMermaid
            requestedEnableKatex = enableKatex
            requestedEnableEmoji = enableEmoji
            requestedEnableTypst = enableTypst
            requestedCodeHighlightTheme = codeHighlightTheme
            requestedCollapseBlockquotesByDefault = collapseBlockquotesByDefault
            requestedShowLineNumbers = showLineNumbers
            requestedShowCopyButtons = showCopyButtons
            requestedNativeToolbarWidth = nativeToolbarWidth

            lastAppearanceMode = appearanceMode
            lastBaseFontSize = baseFontSize
            lastEnableMermaid = enableMermaid
            lastEnableKatex = enableKatex
            lastEnableEmoji = enableEmoji
            lastEnableTypst = enableTypst
            lastCodeHighlightTheme = codeHighlightTheme
            lastNativeToolbarWidth = nativeToolbarWidth

            if fileURL != currentFileURL {
                pendingToggleSearchWhileLoading = false
                pendingToggleSearchURL = nil
                clearActiveOverlayWait(discardPendingRequest: true)
                clearTrackedPendingSearch(discardPendingRequest: true)
                clearTrackedPendingPosition(discardPendingRequest: true)
                activeHTMLPrepareTimeoutWorkItem?.cancel()
                activeHTMLPrepareTimeoutWorkItem = nil
                activeHTMLPrepareAttemptToken?.cancel()
                activeHTMLPrepareAttemptToken = nil
                currentHTMLPrepareID &+= 1
                if let cancelPrepare = activePDFPrepareCancel {
                    activePDFPrepareCancel = nil
                    cancelPrepare.cancel(.documentSwitch)
                }
                if let cancelPrint = activePDFPrintCancel {
                    cancelPrint.cancel(.documentSwitch)
                }
                if let deferred = deferredRenderAfterPDFExport {
                    deferredRenderAfterPDFExport = nil
                    for cb in deferred.reloadCompletions { cb(nil) }
                }
                pendingDeferredPDFExportRequest = nil
                clearPendingHTMLSavePresentation()
                exportInvalidationVersion.next()
                navigationRenderVersion += 1
                requestedNativeGeneration += 1
                canonicalLookupGeneration &+= 1
                lastRenderedContent = ""
                lastCommittedContentByURL = nil
                committedDOMFileURL = nil
                committedDOMCanonicalPath = nil
                committedDOMGeneration = nil
                pendingReadingJourneyNavigation = nil
                pendingReadingJourneySave = nil
                pendingNativeReadingNavigation = nil
                isDOMMountedForCurrentURL = false
                stagedDOMFileURLByGeneration.removeAll()
                stagedDOMCanonicalPathByGeneration.removeAll()
                currentCanonicalFilePath = nil
                diskIsTruncated = nil
                lastKnownFileRevision = nil
                lastFailedFileRevision = nil
                lastObservedDiskRevision = nil
                lastKnownFileSize = 0
                lastKnownFileModificationDate = nil
                accessFailureTracker.reset()
                selectedImageFolders.removeAll()
                diagramExportBridge.cancelAll()
                (webView.configuration.urlSchemeHandler(forURLScheme: "local-md") as? LocalSchemeHandler)?.invalidateResources()
                // R44 Host F-07: Transfer any unresolved PDF/HTML preserved-conflict recoveries
                // to the detached app recovery store BEFORE removing the old document's inline notices
                // so changing URLs never drops displaced files or attributes them to the new document.
                promotePendingPreservedConflictsToDetached()
                // Preserve missing-renderer-resources recovery notice across initial file binding.
                for notice in webView.subviews.compactMap({ $0 as? IncidentNotice }) where notice.failureKind != .rendererResources {
                    notice.removeFromSuperview()
                }
                documentURLIdentityGeneration &+= 1
                clearAllCanonicalLookupWaiters()
                latestLinkClickSequenceByTargetPath.removeAll()
                currentFileURL = fileURL
                // Track any queued position & search handoffs from initial binding WITHOUT calling
                // synchronous `resolvingSymlinksInPath()` on the UI thread (H9-05, H10-06, H12-23).
                if let url = fileURL {
                    let hasPos = DocumentPositionStore.shared.hasPendingRequests
                    let hasSearch = DocumentPositionStore.searchRequests.hasPendingRequests
                    var matchedPos = false
                    var matchedSearch = false
                    if hasPos, let pendingPos = DocumentPositionStore.shared.peek(for: url, canonicalPath: nil, allowBlockingResolve: false) {
                        if !DocumentPositionStore.shared.isClaimedByOther(
                            for: url,
                            id: pendingPos.id,
                            claimantID: coordinatorClaimantID,
                            canonicalPath: nil,
                            allowBlockingResolve: false
                        ) {
                            trackPendingPosition(id: pendingPos.id, url: url, canonicalPath: nil)
                        }
                        matchedPos = true
                    }
                    if hasSearch, let pending = DocumentPositionStore.searchRequests.peek(for: url, canonicalPath: nil, allowBlockingResolve: false) {
                        if !DocumentPositionStore.searchRequests.isClaimedByOther(
                            for: url,
                            id: pending.id,
                            claimantID: coordinatorClaimantID,
                            canonicalPath: nil,
                            allowBlockingResolve: false
                        ) {
                            trackPendingSearch(id: pending.id, url: url, canonicalPath: nil)
                        }
                        matchedSearch = true
                    }
                    if (hasPos && !matchedPos) || (hasSearch && !matchedSearch) {
                        let lookupGen = canonicalLookupGeneration
                        let capturedURLIdentityGen = documentURLIdentityGeneration
                        let resolver = canonicalPathResolverForTesting ?? { DocumentOpenSupport.canonicalPhysicalPath(for: $0) }
                        let slotKey = "position-init:\(capturedURLIdentityGen)"
                        _ = requestCoalescedCanonicalPathLookup(for: url, identityGeneration: capturedURLIdentityGen, slotKey: slotKey, resolver: resolver) { [weak self] resolved in
                            DispatchQueue.main.async {
                                guard let self,
                                      self.canonicalLookupGeneration == lookupGen,
                                      self.documentURLIdentityGeneration == capturedURLIdentityGen,
                                      self.currentFileURL == url else { return }
                                self.currentCanonicalFilePath = resolved
                                if let pendingPos = DocumentPositionStore.shared.peek(for: url, canonicalPath: resolved, allowBlockingResolve: false),
                                   !DocumentPositionStore.shared.isClaimedByOther(
                                       for: url,
                                       id: pendingPos.id,
                                       claimantID: self.coordinatorClaimantID,
                                       canonicalPath: resolved,
                                       allowBlockingResolve: false
                                   ) {
                                    self.trackPendingPosition(id: pendingPos.id, url: url, canonicalPath: resolved)
                                }
                                if let pending = DocumentPositionStore.searchRequests.peek(for: url, canonicalPath: resolved, allowBlockingResolve: false),
                                   !DocumentPositionStore.searchRequests.isClaimedByOther(
                                       for: url,
                                       id: pending.id,
                                       claimantID: self.coordinatorClaimantID,
                                       canonicalPath: resolved,
                                       allowBlockingResolve: false
                                   ) {
                                    self.trackPendingSearch(id: pending.id, url: url, canonicalPath: resolved)
                                }
                            }
                        }
                    }
                }
                startFileMonitoring()
                (webView as? NativeMagnifyingWebView)?.readingZoom = NativeMagnifyingWebView.initialReadingZoom(from: appearancePreferences)
            }

            let request = PendingRenderRequest(
                webView: webView,
                content: content,
                fileURL: fileURL,
                viewMode: viewMode,
                appearanceMode: appearanceMode,
                baseFontSize: baseFontSize,
                enableMermaid: enableMermaid,
                enableKatex: enableKatex,
                enableEmoji: enableEmoji,
                enableTypst: enableTypst,
                codeHighlightTheme: codeHighlightTheme,
                collapseBlockquotesByDefault: collapseBlockquotesByDefault,
                showLineNumbers: showLineNumbers,
                showCopyButtons: showCopyButtons,
                nativeToolbarWidth: nativeToolbarWidth,
                forceFullRender: false,
                isDiskReload: false,
                reloadCompletions: []
            )
            enqueuePendingRender(request)

            if isWebViewLoaded {
                flushPendingRender()
            } else {
                os_log("Coordinator: WebView not ready, queuing render", log: logger, type: .debug)
            }
        }

        private func deferRenderDuringPDFExport(_ deferred: PendingRenderRequest) {
            exportInvalidationVersion.next()
            var stamped = deferred
            if stamped.requestSequence == 0 {
                stamped.requestSequence = allocateRenderRequestSequence()
            }
            if let existing = deferredRenderAfterPDFExport {
                deferredRenderAfterPDFExport = mergeRenderRequests(existing, stamped)
            } else {
                deferredRenderAfterPDFExport = stamped
            }
        }

        private func executeRender(webView: WKWebView, content: String, fileURL: URL?, viewMode: ViewMode, appearanceMode: AppearanceMode, baseFontSize: Double, enableMermaid: Bool, enableKatex: Bool, enableEmoji: Bool, enableTypst: Bool, codeHighlightTheme: String, collapseBlockquotesByDefault: Bool, showLineNumbers: Bool = false, showCopyButtons: Bool = true, nativeToolbarWidth: Int = 296, forceFullRender: Bool = false, isDiskReload: Bool = false, readGeneration: Int = 0, reloadCompletions: [(Bool?) -> Void] = [], isSupersededRetry: Bool = false) {
            if isExportingPDF {
                deferRenderDuringPDFExport(PendingRenderRequest(
                    webView: webView,
                    content: content,
                    fileURL: fileURL,
                    viewMode: viewMode,
                    appearanceMode: appearanceMode,
                    baseFontSize: baseFontSize,
                    enableMermaid: enableMermaid,
                    enableKatex: enableKatex,
                    enableEmoji: enableEmoji,
                    enableTypst: enableTypst,
                    codeHighlightTheme: codeHighlightTheme,
                    collapseBlockquotesByDefault: collapseBlockquotesByDefault,
                    showLineNumbers: showLineNumbers,
                    showCopyButtons: showCopyButtons,
                    nativeToolbarWidth: nativeToolbarWidth,
                    forceFullRender: forceFullRender,
                    isDiskReload: isDiskReload,
                    readGeneration: readGeneration,
                    reloadCompletions: reloadCompletions
                ))
                return
            }

            // H-07: Read rendering preferences from ONE cached in-memory snapshot with ZERO
            // synchronous disk I/O so stalled storage cannot freeze the main thread before watchdog arming.
            let cachedRenderPrefs = appearancePreferences.cachedRenderPreferencesSnapshot()
            let currentUILanguage = cachedRenderPrefs.uiLanguage
            let features = RenderFeatureConfiguration(fontSize: baseFontSize, mermaid: enableMermaid, katex: enableKatex, emoji: enableEmoji, typst: enableTypst, codeTheme: codeHighlightTheme, uiLanguage: currentUILanguage)
            let onlyThemeChanged = RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
                forceFullRender: forceFullRender,
                isPreviewMode: viewMode == .preview,
                wasPreviewMode: lastViewMode == .preview,
                renderingPositionContent: renderingPositionContent,
                contentUnchanged: lastRenderedContent.utf8.elementsEqual(content.utf8),
                fileURLUnchanged: fileURL == lastRenderedFileURL,
                truncatedUnchanged: lastRenderedTruncated == (diskIsTruncated ?? modelIsTruncated),
                featuresUnchanged: lastRenderedFeatures == features,
                presentationUnchanged: collapseBlockquotesByDefault == lastCollapseBlockquotesByDefault
                    && showLineNumbers == lastShowLineNumbers
                    && showCopyButtons == lastShowCopyButtons
            )
            if onlyThemeChanged {
                let resolvedTheme = WebRendererHost.resolvedTheme(for: webView)
                let target = ResolvedThemeTarget(mode: appearanceMode, resolvedTheme: resolvedTheme)
                if inFlightThemeTarget == nil,
                   (requestedThemeTarget == nil || requestedThemeTarget == target),
                   lastAppliedThemeTarget == target {
                    // Skip no-op `window.updateTheme(...)` so unchanged `updateNSView` passes never
                    // bump `themeRevision` and abort an in-flight HTML export (H7-06).
                    for cb in reloadCompletions { cb(true) }
                    return
                }
                os_log("🔵 FAST PATH: only theme changed, viewMode=%{public}@ lastViewMode=%{public}@", log: logger, type: .debug, String(describing: viewMode), String(describing: lastViewMode))
                lastAppearanceMode = appearanceMode
                requestedThemeTarget = target
                pendingThemeReloadCompletions.append(contentsOf: reloadCompletions)
                if inFlightThemeTarget == nil {
                    dispatchNextThemeUpdate(in: webView)
                }
                return
            }

            // R42 Host F-15: Skip redundant full Source renders when only an independent setter
            // (such as Default Copy Format or Contents Position) changed on an already-healthy,
            // committed Source view, preserving DOM selection, diff marks, and export generation.
            if !forceFullRender,
               viewMode == .source,
               lastViewMode == .source,
               !renderingPositionContent,
               isDOMMountedForCurrentURL,
               committedDOMFileURL == fileURL,
               lastCommittedNativeGeneration == requestedNativeGeneration,
               lastRenderedContent.utf8.elementsEqual(content.utf8),
               fileURL == lastRenderedFileURL,
               lastRenderedTruncated == (diskIsTruncated ?? modelIsTruncated),
               lastRenderedFeatures == features,
               collapseBlockquotesByDefault == lastCollapseBlockquotesByDefault,
               showLineNumbers == lastShowLineNumbers,
               showCopyButtons == lastShowCopyButtons,
               !themeSyncFailed,
               inFlightThemeTarget == nil {
                let resolvedTheme = WebRendererHost.resolvedTheme(for: webView)
                let target = ResolvedThemeTarget(mode: appearanceMode, resolvedTheme: resolvedTheme)
                let hasPendingRenderFailure = webView.subviews.compactMap { $0 as? IncidentNotice }.contains {
                    !$0.isFallbackOverlay && ($0.failureKind == .renderer || $0.failureKind == .source)
                }
                if lastAppliedThemeTarget == target,
                   (requestedThemeTarget == nil || requestedThemeTarget == target),
                   !hasPendingRenderFailure {
                    for cb in reloadCompletions { cb(true) }
                    return
                }
            }

            os_log("🟡 FULL RENDER: viewMode=%{public}@ lastViewMode was=%{public}@", log: logger, type: .debug, String(describing: viewMode), String(describing: lastViewMode))
            // Invalidate any in-flight theme-only callbacks and theme timeout before starting a full render (H8-03, H12-07).
            activeThemeTimeoutWorkItem?.cancel()
            activeThemeTimeoutWorkItem = nil
            themeUpdateSequence &+= 1
            inFlightThemeTarget = nil
            requestedThemeTarget = nil
            lastAppliedThemeTarget = nil
            themeSyncFailed = false
            if !pendingThemeReloadCompletions.isEmpty {
                let staleThemeCallbacks = pendingThemeReloadCompletions
                pendingThemeReloadCompletions.removeAll()
                for cb in staleThemeCallbacks { cb(nil) }
            }
            // Carry forward an in-flight disk reload's readGeneration & callbacks when a mode/font
            // switch supersedes the async analysis/JS render for the EXACT same file & content (H5-04).
            var effectiveIsDiskReload = isDiskReload
            var effectiveReadGeneration = readGeneration
            var effectiveReloadCompletions = reloadCompletions
            if let prior = inFlightDiskReload {
                if prior.fileURL == fileURL && prior.content.utf8.elementsEqual(content.utf8) {
                    effectiveIsDiskReload = true
                    effectiveReadGeneration = max(effectiveReadGeneration, prior.readGeneration)
                    effectiveReloadCompletions = prior.completions + effectiveReloadCompletions
                    inFlightDiskReload = nil
                } else {
                    inFlightDiskReload = nil
                    for cb in prior.completions { cb(nil) }
                }
            }

            // Only supply a prior diff baseline from a SUCCESSFULLY COMMITTED render of the SAME
            // document so document switches and failed intermediate renders never leak prevContent (H9-07).
            let previousContent: String = (lastCommittedContentByURL?.url == fileURL) ? (lastCommittedContentByURL?.content ?? "") : ""
            lastRenderedContent = content
            lastRenderedTruncated = diskIsTruncated ?? modelIsTruncated
            lastRenderedFeatures = features
            lastRenderedFileURL = fileURL
            lastViewMode = viewMode
            lastCollapseBlockquotesByDefault = collapseBlockquotesByDefault
            lastShowLineNumbers = showLineNumbers
            lastShowCopyButtons = showCopyButtons
            lastNativeToolbarWidth = nativeToolbarWidth

            let isStandaloneMermaidFile = (fileURL?.pathExtension.lowercased() == "mmd")
            let hasVirtualMermaidWrapper = (viewMode == .preview && isStandaloneMermaidFile)
            let capturedViewMode = viewMode

            let capturedRenderVersion = renderVersion.next()
            let renderVersionCounter = renderVersion
            activeRenderAnalysisTask?.cancel()
            activeRenderAnalysisTask = nil
            if effectiveIsDiskReload {
                inFlightDiskReload = InFlightDiskReloadState(
                    content: content,
                    fileURL: fileURL,
                    readGeneration: effectiveReadGeneration,
                    completions: effectiveReloadCompletions,
                    renderVersion: capturedRenderVersion
                )
            }
            let takeOwnedCompletions: () -> [(Bool?) -> Void] = { [weak self] in
                guard let self else { return [] }
                if effectiveIsDiskReload {
                    if let current = self.inFlightDiskReload, current.renderVersion == capturedRenderVersion {
                        self.inFlightDiskReload = nil
                        return current.completions
                    }
                    // Already adopted by a newer render for the same content (H5-04).
                    return []
                }
                return effectiveReloadCompletions
            }
            navigationRenderVersion += 1
            requestedNativeGeneration += 1
            let generation = navigationRenderVersion
            let capturedRequestedGen = requestedNativeGeneration
            let capturedTheme = WebRendererHost.resolvedTheme(for: webView)
            let capturedImageFolders = fileURL.map { [$0.deletingLastPathComponent()] + Array(selectedImageFolders) } ?? []
            let capturedDefaultCopyFormat = cachedRenderPrefs.defaultCopyFormat.rawValue
            let capturedContentsSide = cachedRenderPrefs.contentsSide.rawValue
            let capturedTruncated = diskIsTruncated ?? modelIsTruncated
            let shouldScanImages = viewMode == .preview && fileURL != nil && fileURL?.pathExtension.lowercased() != "tsv"

            renderingPositionContent = true
            starReminder?.rendering()
            usage.rendering()

            // Arm ONE generation-bound native deadline BEFORE canonical-path resolution and image/SVG
            // analysis so a stalled mount cannot wedge rendering or exports past the render timeout (H11-12, H18-13).
            let renderSettleLock = NSLock()
            var renderSettled = false
            var stagedFeedbackGenerationForTimeout: String? = nil
            func claimRenderSettlement() -> Bool {
                renderSettleLock.lock()
                defer { renderSettleLock.unlock() }
                guard !renderSettled else { return false }
                renderSettled = true
                return true
            }
            self.activeRenderTimeoutWorkItem?.cancel()
            let renderDeadlineSeconds = self.renderTimeoutForTesting ?? 25.0
            let timeoutWork = DispatchWorkItem { [weak self, weak webView] in
                guard claimRenderSettlement() else { return }
                guard let self else { return }
                self.activeRenderTimeoutWorkItem = nil
                guard let webView,
                      self.currentWebView === webView,
                      generation == self.navigationRenderVersion,
                      self.renderVersion.isCurrent(capturedRenderVersion),
                      self.currentFileURL == fileURL else {
                    if let stagedGen = stagedFeedbackGenerationForTimeout {
                        self.discardStagedGeneration(stagedGen)
                    }
                    for cb in takeOwnedCompletions() { cb(nil) }
                    return
                }
                _ = self.renderVersion.next()
                self.activeRenderAnalysisTask?.cancel()
                self.activeRenderAnalysisTask = nil
                self.renderingPositionContent = false
                self.lastRenderedFeatures = nil
                self.pendingDeferredPDFExportRequest = nil
                self.starReminder?.pauseForRendererLoss()
                self.usage.pauseForRendererLoss()
                if let stagedGen = stagedFeedbackGenerationForTimeout {
                    self.discardStagedGeneration(stagedGen)
                }
                self.showFailure(
                    viewMode == .source ? .source : .renderer,
                    reason: .operationFailed,
                    stage: "timeout",
                    recoveryTitle: "Reload",
                    recovery: { [weak self] in self?.retryPreview() }
                )
                for cb in takeOwnedCompletions() { cb(false) }
            }
            self.activeRenderTimeoutWorkItem = timeoutWork
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, renderDeadlineSeconds), execute: timeoutWork)

            // Source-only, untitled, and TSV renders need ZERO filesystem image analysis, so they
            // MUST NOT wait on or fail due to stalled preview image-analysis workers (H24-30).
            let analysisLimiter = self.analysisWorkerLimiter
            let acquiredAnalysisSlot: Bool
            if shouldScanImages {
                acquiredAnalysisSlot = analysisLimiter.tryAcquire()
                if !acquiredAnalysisSlot {
                    if claimRenderSettlement() {
                        timeoutWork.cancel()
                        if self.activeRenderTimeoutWorkItem === timeoutWork {
                            self.activeRenderTimeoutWorkItem = nil
                        }
                        _ = self.renderVersion.next()
                        self.renderingPositionContent = false
                        self.lastRenderedFeatures = nil
                        self.pendingDeferredPDFExportRequest = nil
                        self.starReminder?.pauseForRendererLoss()
                        self.usage.pauseForRendererLoss()
                        self.showFailure(
                            .renderer,
                            guidance: "Image analysis is still waiting on storage. View Source to read the in-memory text, or reload once storage responds.",
                            error: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)),
                            reason: .operationFailed,
                            stage: "timeout",
                            recoveryTitle: "View Source",
                            recovery: { [weak self] in
                                guard let self else { return }
                                if let hook = self.switchToSourceModeForTesting {
                                    hook()
                                } else if let owningWindow = self.currentWebView?.window {
                                    // R60 H-F05: Select Source idempotently on this owning window
                                    // instead of toggling, so pressing View Source while a Source
                                    // render is already pending never switches back to Preview.
                                    DocumentViewModeSelection.shared.selectSourceMode(for: owningWindow)
                                } else {
                                    self.retryPreview()
                                }
                            }
                        )
                        for cb in takeOwnedCompletions() { cb(false) }
                    }
                    return
                }
            } else {
                acquiredAnalysisSlot = false
            }
            let customAnalysisProvider = self.renderAnalysisProviderForTesting
            let onPrepareHook = self.onPrepareRenderContentThreadForTesting
            let canonicalPathResolver = self.canonicalPathResolverForTesting ?? { ReadingJourneyStore.path($0) }
            let cachedCanonicalPathOnMain = self.currentCanonicalFilePath
            let capturedURLIdentityGen = self.documentURLIdentityGeneration
            // H34-06: Capture user zoom revision at render start so a zoom command executed while
            // rendering is never overwritten by the older saved snapshot zoom upon completion.
            let capturedUserZoomRevision = (webView as? NativeMagnifyingWebView)?.userZoomRevision ?? 0
            let tsvGraceSeconds = max(0.01, self.tsvCanonicalGraceSecondsForTesting ?? 0.15)

            activeRenderAnalysisTask = Task.detached(priority: .userInitiated) { [weak self, weak webView] in
                defer { if acquiredAnalysisSlot { analysisLimiter.release() } }
                // Capture `renderVersionCounter` independently of `self` so teardown cancels
                // the scan at its next checkpoint without retaining the coordinator (H7-09).
                let isObsolete: () -> Bool = {
                    Task.isCancelled || !renderVersionCounter.isCurrent(capturedRenderVersion)
                }

                // H9-14, H24-30, H25-22, H26-11, H27-13, H28-05, H28-06, H34-07:
                // Coalesce & bound physical canonical path lookups per file independently of image
                // scanning so retrying a stalled TSV or Source render never accumulates blocked
                // lookups. Source renders mount immediately from memory; non-image previews (TSV)
                // wait at most a brief bounded grace for an instant local lookup (preserving initial
                // documentId/readingState on healthy disks) and otherwise mount from memory and
                // bind the resolved path once storage responds.
                let resolvedCanonicalPath: String?
                if let cachedCanonicalPathOnMain {
                    resolvedCanonicalPath = cachedCanonicalPathOnMain
                } else if viewMode == .source {
                    resolvedCanonicalPath = nil
                    // H27-13, H34-07, H-24 & R48 Host F-03: Always schedule the bounded coalescing
                    // canonical lookup on its own independent limiter (never skipped when unrelated
                    // preview image-analysis workers are saturated) so Source renders reliably bind
                    // reading history, saved position, and deferred navigation.
                    if let url = fileURL, let self {
                        let slotKey = "late-bind:\(capturedURLIdentityGen)"
                        _ = self.requestCoalescedCanonicalPathLookup(for: url, identityGeneration: capturedURLIdentityGen, slotKey: slotKey, resolver: canonicalPathResolver) { [weak self] resolved in
                            Task { @MainActor [weak self] in
                                guard let self,
                                      self.currentFileURL == url,
                                      self.documentURLIdentityGeneration == capturedURLIdentityGen else { return }
                                if self.currentCanonicalFilePath == nil {
                                    self.currentCanonicalFilePath = resolved
                                }
                                if let liveWebView = self.currentWebView,
                                   self.committedDOMFileURL == url,
                                   self.committedDOMCanonicalPath == nil,
                                   self.isDOMMountedForCurrentURL {
                                    self.bindResolvedCanonicalPathToCurrentRender(resolved, for: url, in: liveWebView)
                                }
                            }
                        }
                    }
                } else if customAnalysisProvider != nil && shouldScanImages {
                    resolvedCanonicalPath = nil
                } else if !shouldScanImages, let url = fileURL, let self {
                    // H-24: Register ONE replaceable late-binding waiter per URL generation and
                    // a removable grace-period waiter that unregisters immediately when the brief
                    // grace ends so stalled TSV reloads never accumulate locks/semaphores or closures.
                    let lateSlotKey = "late-bind:\(capturedURLIdentityGen)"
                    _ = self.requestCoalescedCanonicalPathLookup(for: url, identityGeneration: capturedURLIdentityGen, slotKey: lateSlotKey, resolver: canonicalPathResolver) { [weak self] resolved in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  self.currentFileURL == url,
                                  self.documentURLIdentityGeneration == capturedURLIdentityGen else { return }
                            if self.currentCanonicalFilePath == nil {
                                self.currentCanonicalFilePath = resolved
                            }
                            if let liveWebView = self.currentWebView,
                               self.committedDOMFileURL == url,
                               self.committedDOMCanonicalPath == nil,
                               self.isDOMMountedForCurrentURL {
                                self.bindResolvedCanonicalPathToCurrentRender(resolved, for: url, in: liveWebView)
                            }
                        }
                    }
                    let graceSem = DispatchSemaphore(value: 0)
                    let valueLock = NSLock()
                    var earlyResolved: String? = nil
                    var settledEarly = false
                    let graceSlotKey = "tsv-grace:\(capturedURLIdentityGen)"
                    let graceWaiterID = self.requestCoalescedCanonicalPathLookup(
                        for: url,
                        identityGeneration: capturedURLIdentityGen,
                        slotKey: graceSlotKey,
                        onCancel: {
                            valueLock.lock()
                            let shouldSignal = !settledEarly
                            settledEarly = true
                            valueLock.unlock()
                            if shouldSignal {
                                graceSem.signal()
                            }
                        },
                        resolver: canonicalPathResolver
                    ) { resolved in
                        valueLock.lock()
                        let wasEarly = !settledEarly
                        if wasEarly {
                            earlyResolved = resolved
                        }
                        valueLock.unlock()
                        if wasEarly {
                            graceSem.signal()
                        }
                    }
                    if let graceWaiterID {
                        _ = graceSem.wait(timeout: .now() + tsvGraceSeconds)
                        valueLock.lock()
                        settledEarly = true
                        resolvedCanonicalPath = earlyResolved
                        valueLock.unlock()
                        self.cancelCanonicalLookupWaiter(graceWaiterID, for: url, identityGeneration: capturedURLIdentityGen)
                    } else {
                        resolvedCanonicalPath = nil
                    }
                } else if let url = fileURL, let self {
                    // H27-13 & R48 Host F-03: Account synchronous preview canonical path lookups
                    // against `canonicalLookupLimiter` so stalled path lookups saturate the
                    // canonical pool (preventing View Source from spawning a 3rd blocked resolver)
                    // while unrelated image-analysis saturation never skips canonical lookups.
                    if self.canonicalLookupLimiter.tryAcquire() {
                        defer {
                            self.canonicalLookupLimiter.release()
                            self.drainPendingCanonicalLookups()
                        }
                        resolvedCanonicalPath = canonicalPathResolver(url)
                    } else {
                        resolvedCanonicalPath = nil
                        let lateSlotKey = "late-bind:\(capturedURLIdentityGen)"
                        _ = self.requestCoalescedCanonicalPathLookup(for: url, identityGeneration: capturedURLIdentityGen, slotKey: lateSlotKey, resolver: canonicalPathResolver) { [weak self] resolved in
                            Task { @MainActor [weak self] in
                                guard let self,
                                      self.currentFileURL == url,
                                      self.documentURLIdentityGeneration == capturedURLIdentityGen else { return }
                                if self.currentCanonicalFilePath == nil {
                                    self.currentCanonicalFilePath = resolved
                                }
                                if let liveWebView = self.currentWebView,
                                   self.committedDOMFileURL == url,
                                   self.committedDOMCanonicalPath == nil,
                                   self.isDOMMountedForCurrentURL {
                                    self.bindResolvedCanonicalPathToCurrentRender(resolved, for: url, in: liveWebView)
                                }
                            }
                        }
                    }
                } else {
                    resolvedCanonicalPath = nil
                }

                // R59 H-F04: Prepare render content off the main actor with cancellation checks so
                // large (up to 32 MiB) documents never serialize or copy multiple times on UI thread.
                if customAnalysisProvider == nil && isObsolete() { return }
                onPrepareHook?(Thread.isMainThread)
                let preparedContent = WebRendererHost.prepareRenderContent(
                    content,
                    for: fileURL,
                    isSourceView: capturedViewMode == .source
                )
                if customAnalysisProvider == nil && isObsolete() { return }

                let imageAnalysis: MarkdownImageDataCollector.AnalysisResult?
                if shouldScanImages, let url = fileURL {
                    if let customAnalysisProvider {
                        imageAnalysis = customAnalysisProvider(url, preparedContent, capturedImageFolders, isObsolete)
                    } else {
                        imageAnalysis = MarkdownImageDataCollector.analyze(
                            from: url,
                            content: preparedContent,
                            limits: .hostApp,
                            inlineFileExtensions: ["svg"],
                            includeInlinePayload: true,
                            absoluteImageFolders: capturedImageFolders,
                            shouldCancel: isObsolete
                        )
                    }
                } else {
                    imageAnalysis = nil
                }

                if isObsolete() {
                    await MainActor.run {
                        for cb in takeOwnedCompletions() { cb(nil) }
                    }
                    return
                }
                guard let self else { return }

                // Resolve canonical path off-main after a custom image-analysis provider finishes
                // so committed renders always carry a physical canonical path without blocking
                // custom analysis entry or resolving symlinks synchronously on the main thread (H21-11, R41 F-09).
                let finalResolvedCanonicalPath: String?
                if let resolvedCanonicalPath {
                    finalResolvedCanonicalPath = resolvedCanonicalPath
                } else if customAnalysisProvider != nil && shouldScanImages, let url = fileURL {
                    finalResolvedCanonicalPath = canonicalPathResolver(url)
                } else {
                    finalResolvedCanonicalPath = nil
                }

                var options: [String: Any] = ["context": "app", "isFileBacked": fileURL != nil]
                if let url = fileURL {
                    options["filename"] = url.lastPathComponent
                    // Use the collector's canonical directory for renderer image resolution so
                    // parent-relative paths (`../img.png`) through symlinked directories resolve
                    // identically to `MarkdownImageDataCollector` authorized scheme keys (Q15-07).
                    options["baseUrl"] = imageAnalysis?.canonicalBaseDirectory.path ?? url.deletingLastPathComponent().path
                    options["canChooseImageFolder"] = true
                    if let payload = imageAnalysis?.inlinePayload, !payload.isEmpty {
                        options["imageAssets"] = payload.assets
                        options["imageAliases"] = payload.aliases
                    }
                }
                options["theme"] = capturedTheme
                options["appearanceMode"] = appearanceMode.rawValue
                options["fontSize"] = baseFontSize
                options["codeHighlightTheme"] = codeHighlightTheme
                options["enableMermaid"] = enableMermaid
                options["enableKatex"] = enableKatex
                options["enableEmoji"] = enableEmoji
                options["enableTypst"] = enableTypst
                options["collapseBlockquotes"] = collapseBlockquotesByDefault
                options["showLineNumbers"] = showLineNumbers
                options["showCopyButtons"] = showCopyButtons
                options["defaultCopyFormat"] = capturedDefaultCopyFormat
                options["contentsSide"] = capturedContentsSide
                options["uiLanguage"] = currentUILanguage
                options["nativeToolbarWidth"] = nativeToolbarWidth
                options["renderVersion"] = capturedRenderVersion
                if fileURL?.pathExtension.lowercased() == "tsv" {
                    options["format"] = "tsv"
                    options["isTruncated"] = capturedTruncated
                }
                let hasDistinctPreviousContent = !previousContent.isEmpty && !previousContent.utf8.elementsEqual(content.utf8)
                // R59 H-F04: Send `prevContent` AT MOST ONCE for the selected renderer: Source view
                // receives it as the dedicated `prev` argument of `window.renderSource`, while
                // Preview view receives it inside `options.prevContent`.
                if hasDistinctPreviousContent && capturedViewMode != .source {
                    options["prevContent"] = previousContent
                }
                if isObsolete() { return }

                await MainActor.run {
                    guard let webView,
                          self.currentWebView === webView,
                          (self.isWebViewLoaded || self.renderJavaScriptEvaluatorForTesting != nil || self.renderStructuredCallForTesting != nil),
                          generation == self.navigationRenderVersion,
                          self.renderVersion.isCurrent(capturedRenderVersion),
                          self.currentFileURL == fileURL else {
                        if claimRenderSettlement() {
                            timeoutWork.cancel()
                            if self.activeRenderTimeoutWorkItem === timeoutWork {
                                self.activeRenderTimeoutWorkItem = nil
                            }
                        }
                        for cb in takeOwnedCompletions() { cb(nil) }
                        return
                    }

                    if let finalResolvedCanonicalPath {
                        self.currentCanonicalFilePath = finalResolvedCanonicalPath
                    }
                    // Pick up a deferred canonical path if it already finished before options encoding (H28-06).
                    let effectiveCanonicalPath = finalResolvedCanonicalPath ?? self.currentCanonicalFilePath

                    // Do not mutate the live WebView DOM if PDF printing began while image analysis was running.
                    if self.isExportingPDF {
                        if claimRenderSettlement() {
                            timeoutWork.cancel()
                            if self.activeRenderTimeoutWorkItem === timeoutWork {
                                self.activeRenderTimeoutWorkItem = nil
                            }
                        }
                        self.renderingPositionContent = false
                        let deferredCallbacks = takeOwnedCompletions()
                        self.deferRenderDuringPDFExport(PendingRenderRequest(
                            webView: webView,
                            content: content,
                            fileURL: fileURL,
                            viewMode: viewMode,
                            appearanceMode: appearanceMode,
                            baseFontSize: baseFontSize,
                            enableMermaid: enableMermaid,
                            enableKatex: enableKatex,
                            enableEmoji: enableEmoji,
                            enableTypst: enableTypst,
                            codeHighlightTheme: codeHighlightTheme,
                            collapseBlockquotesByDefault: collapseBlockquotesByDefault,
                            showLineNumbers: showLineNumbers,
                            showCopyButtons: showCopyButtons,
                            nativeToolbarWidth: nativeToolbarWidth,
                            forceFullRender: true,
                            isDiskReload: effectiveIsDiskReload,
                            readGeneration: effectiveReadGeneration,
                            reloadCompletions: deferredCallbacks
                        ))
                        return
                    }

                    var renderedSnapshotZoom: Double? = nil
                    if let canonicalPath = effectiveCanonicalPath {
                        let journeyOptions = ReadingJourneyBridge.options(canonicalPath: canonicalPath)
                        if let readingState = journeyOptions["readingState"] as? [String: Any],
                           let z = readingState["zoom"] as? Double {
                            renderedSnapshotZoom = z
                        }
                        options.merge(journeyOptions) { _, new in new }
                    }
                    if renderedSnapshotZoom == nil {
                        // Send the host's requested initial/global zoom directly in render options so
                        // `beginReadingRender` cancelling an unexecuted RAF never resets zoom to 100% (H14-11).
                        let desiredZoomCG: CGFloat
                        if self.hasAppliedInitialZoomReset, let magnifying = webView as? NativeMagnifyingWebView {
                            desiredZoomCG = magnifying.readingZoom
                        } else {
                            desiredZoomCG = NativeMagnifyingWebView.initialReadingZoom(from: self.appearancePreferences)
                        }
                        let desiredZoom = Double(desiredZoomCG)
                        if desiredZoom.isFinite && desiredZoom > 0 {
                            options["initialZoom"] = desiredZoom
                        }
                    }

                    // Stage feedback scope for same-document updates so existing inline error controls stay
                    // active until the replacement DOM commits via `domCommitted` or completion (H9-10).
                    let isSameDocumentUpdate = (self.lastCommittedContentByURL != nil && self.lastCommittedContentByURL?.url == fileURL)
                    let feedbackGeneration: String
                    if isSameDocumentUpdate {
                        feedbackGeneration = self.errorRegistry.stageDocument()
                    } else {
                        feedbackGeneration = self.errorRegistry.beginDocument()
                        self.stagedDOMFileURLByGeneration.removeAll()
                        self.stagedDOMCanonicalPathByGeneration.removeAll()
                        self.diagramExportBridge.retireNotices(forScopeChangedTo: feedbackGeneration)
                    }
                    if renderedSnapshotZoom != nil {
                        self.appliedReadingSnapshotGeneration = feedbackGeneration
                        self.pendingDeferredColdReadingRestore = false
                        self.appliedProvisionalInitialZoom = false
                    } else if !isSameDocumentUpdate {
                        self.appliedReadingSnapshotGeneration = nil
                        self.userInteractedReadingGeneration = nil
                        self.activeExplicitPositionNavigationSequence = nil
                        self.renderStartUserZoomRevisionForReading = capturedUserZoomRevision
                    }
                    self.stagedDOMFileURLByGeneration[feedbackGeneration] = fileURL
                    if let canonical = self.currentCanonicalFilePath {
                        self.stagedDOMCanonicalPathByGeneration[feedbackGeneration] = canonical
                    }
                    stagedFeedbackGenerationForTimeout = feedbackGeneration
                    options["documentGeneration"] = feedbackGeneration

                    if let handler = webView.configuration.urlSchemeHandler(forURLScheme: "local-md") as? LocalSchemeHandler {
                        if let analysis = imageAnalysis {
                            handler.setAuthorizedResources(
                                analysis.authorizedResources,
                                baseDirectory: analysis.canonicalBaseDirectory,
                                prefixAliases: analysis.prefixAliases
                            )
                        } else if let url = fileURL {
                            handler.setAuthorizedResources([], baseDirectory: url.deletingLastPathComponent())
                        } else {
                            handler.invalidateResources()
                        }
                    }

                    // H35-07 & R40 F-07: Freeze captured format from the document URL independently
                    // of Preview's virtual Markdown fence wrapper so Source view inline failures
                    // still package standalone `.mmd` files as `document.mmd` with Mermaid metadata,
                    // while wrapper line offsets apply only in Preview where the fence is injected.
                    let stagedFormat: FeedbackDocumentFormat = isStandaloneMermaidFile
                        ? .mermaid
                        : (fileURL?.pathExtension.lowercased() == "tsv" ? .tsv : .markdown)
                    let stagedScope: FeedbackPreviewWindowScope = capturedTruncated ? .head : .full
                    self.errorRegistry.setStagedContext(
                        forGeneration: feedbackGeneration,
                        sourceContext: { (content, fileURL) },
                        sourceLineOffset: nil,
                        sourceVirtualWrapperLines: hasVirtualMermaidWrapper ? { (leading: 1, trailing: 1) } : nil,
                        sourceWindowMetadata: { (format: stagedFormat, scope: stagedScope, startLineUnknown: false) },
                        captureSettingsOverrides: nil
                    )
                    ErrorFeedback.capture(
                        .renderer,
                        phase: .started,
                        scope: self.errorRegistry.scopeUUID(forGeneration: feedbackGeneration),
                        useCachedPreferences: true
                    )
                    webView.evaluateJavaScript(
                        "window.setFeedbackGeneration && window.setFeedbackGeneration('\(feedbackGeneration)', { sameDocument: \(isSameDocumentUpdate ? "true" : "false") });",
                        completionHandler: nil
                    )

                    let callJs: String
                    var callArguments: [String: Any] = [
                        "content": preparedContent,
                        "options": options
                    ]
                    if viewMode == .source {
                        let themeStr = capturedTheme == "dark" ? "dark" : "light"
                        callArguments["theme"] = themeStr
                        if hasDistinctPreviousContent {
                            callArguments["prev"] = previousContent
                            callJs = """
                            window.renderSource(content, theme, prev, options);
                            const st = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
                            const hasInlineError = !!document.querySelector('#markdown-preview .source-render-error') && !!document.querySelector('#markdown-preview .error-feedback-controls');
                            const effectiveZoom = typeof window.getReadingZoom === 'function' ? window.getReadingZoom() : null;
                            return st && typeof st === 'object' ? Object.assign({}, st, { hasInlineError: hasInlineError, effectiveZoom: effectiveZoom }) : { status: null, hasInlineError: hasInlineError, effectiveZoom: effectiveZoom };
                            """
                        } else {
                            callJs = """
                            window.renderSource(content, theme, undefined, options);
                            const st = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
                            const hasInlineError = !!document.querySelector('#markdown-preview .source-render-error') && !!document.querySelector('#markdown-preview .error-feedback-controls');
                            const effectiveZoom = typeof window.getReadingZoom === 'function' ? window.getReadingZoom() : null;
                            return st && typeof st === 'object' ? Object.assign({}, st, { hasInlineError: hasInlineError, effectiveZoom: effectiveZoom }) : { status: null, hasInlineError: hasInlineError, effectiveZoom: effectiveZoom };
                            """
                        }
                        os_log("🔴 Calling renderSource", log: self.logger, type: .debug)
                    } else {
                        callJs = """
                        await window.renderMarkdown(content, options);
                        const st = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
                        const hasInlineError = !!document.querySelector('#markdown-preview .render-error') && !!document.querySelector('#markdown-preview .error-feedback-controls');
                        const effectiveZoom = typeof window.getReadingZoom === 'function' ? window.getReadingZoom() : null;
                        return st && typeof st === 'object' ? Object.assign({}, st, { hasInlineError: hasInlineError, effectiveZoom: effectiveZoom }) : { status: null, hasInlineError: hasInlineError, effectiveZoom: effectiveZoom };
                        """
                        os_log("🟢 Calling renderMarkdown", log: self.logger, type: .debug)
                    }

                    webView.evaluateJavaScript("window.clearDiffMarks && window.clearDiffMarks();", completionHandler: nil)

                    let runRenderJS: (@escaping (Result<Any, Error>) -> Void) -> Void
                    if let structuredHook = self.renderStructuredCallForTesting {
                        let frozenArgs = callArguments
                        runRenderJS = { cb in structuredHook(callJs, frozenArgs, cb) }
                    } else if let legacyHook = self.renderJavaScriptEvaluatorForTesting {
                        // Legacy test-hook compatibility: serialize only when an older test explicitly
                        // installed `renderJavaScriptEvaluatorForTesting` to inspect script text.
                        let legacyScript: String = {
                            guard let cData = try? JSONSerialization.data(withJSONObject: [preparedContent]),
                                  let cArr = String(data: cData, encoding: .utf8),
                                  let oData = try? JSONSerialization.data(withJSONObject: options),
                                  let oJson = String(data: oData, encoding: .utf8) else {
                                return callJs
                            }
                            let cArg = String(cArr.dropFirst().dropLast())
                            if viewMode == .source {
                                let themeStr = capturedTheme == "dark" ? "dark" : "light"
                                let pArg: String
                                if hasDistinctPreviousContent,
                                   let pData = try? JSONSerialization.data(withJSONObject: [previousContent]),
                                   let pArr = String(data: pData, encoding: .utf8) {
                                    pArg = String(pArr.dropFirst().dropLast())
                                } else {
                                    pArg = "undefined"
                                }
                                return "window.renderSource(\(cArg), \"\(themeStr)\", \(pArg), \(oJson));"
                            }
                            return "await window.renderMarkdown(\(cArg), \(oJson));"
                        }()
                        runRenderJS = { cb in legacyHook(legacyScript, cb) }
                    } else {
                        let frozenArgs = callArguments
                        runRenderJS = { cb in
                            webView.callAsyncJavaScript(callJs, arguments: frozenArgs, in: nil, in: .page, completionHandler: cb)
                        }
                    }
                    runRenderJS { [weak self, weak webView] result in
                        guard claimRenderSettlement() else { return }
                        timeoutWork.cancel()
                        guard let self else { return }
                        if self.activeRenderTimeoutWorkItem === timeoutWork {
                            self.activeRenderTimeoutWorkItem = nil
                        }
                        guard let webView,
                              self.currentWebView === webView,
                              (self.isWebViewLoaded || self.renderJavaScriptEvaluatorForTesting != nil || self.renderStructuredCallForTesting != nil),
                              generation == self.navigationRenderVersion,
                              self.renderVersion.isCurrent(capturedRenderVersion),
                              self.currentFileURL == fileURL else {
                            self.discardStagedGeneration(feedbackGeneration)
                            for cb in takeOwnedCompletions() { cb(nil) }
                            return
                        }
                        self.renderingPositionContent = false
                        let ownedCompletions = takeOwnedCompletions()
                        switch result {
                        case .failure(let error):
                            let nsError = error as NSError
                            self.lastRenderedFeatures = nil
                            self.pendingDeferredPDFExportRequest = nil
                            // Release visible Star reminder ownership on terminal render failure (H9-47).
                            self.starReminder?.pauseForRendererLoss()
                            self.discardStagedGeneration(feedbackGeneration)
                            os_log("JS render failed (domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                            self.showFailure(viewMode == .source ? .source : .renderer, error: error)
                            for cb in ownedCompletions { cb(false) }
                        case .success(let value):
                            let status = (value as? [String: Any])?["status"] as? String
                            if status == "superseded" {
                                // Current native render reported superseded with no newer host render:
                                // invalidate feature cache so future updates never hit theme-only fast path,
                                // and run at most one bounded full-render retry or show Reload Preview (H22-14).
                                self.lastRenderedFeatures = nil
                                self.discardStagedGeneration(feedbackGeneration)
                                if !isSupersededRetry && self.pendingRenderRequest == nil {
                                    self.executeRender(
                                        webView: webView,
                                        content: content,
                                        fileURL: fileURL,
                                        viewMode: viewMode,
                                        appearanceMode: appearanceMode,
                                        baseFontSize: baseFontSize,
                                        enableMermaid: enableMermaid,
                                        enableKatex: enableKatex,
                                        enableEmoji: enableEmoji,
                                        enableTypst: enableTypst,
                                        codeHighlightTheme: codeHighlightTheme,
                                        collapseBlockquotesByDefault: collapseBlockquotesByDefault,
                                        showLineNumbers: showLineNumbers,
                                        showCopyButtons: showCopyButtons,
                                        nativeToolbarWidth: nativeToolbarWidth,
                                        forceFullRender: true,
                                        isDiskReload: effectiveIsDiskReload,
                                        readGeneration: effectiveReadGeneration,
                                        reloadCompletions: ownedCompletions,
                                        isSupersededRetry: true
                                    )
                                    return
                                }
                                self.pendingDeferredPDFExportRequest = nil
                                self.starReminder?.pauseForRendererLoss()
                                self.showFailure(viewMode == .source ? .source : .renderer, recoveryTitle: "Reload Preview", recovery: { [weak self] in
                                    self?.retryPreview()
                                })
                                for cb in ownedCompletions { cb(false) }
                                return
                            }
                            if status == "failed" {
                                self.lastRenderedFeatures = nil
                                self.pendingDeferredPDFExportRequest = nil
                                // Release visible Star reminder ownership on explicit failed render status (H9-47).
                                self.starReminder?.pauseForRendererLoss()
                                os_log("JS renderer reported failed render status", log: self.logger, type: .error)
                                let hasInlineError = (value as? [String: Any])?["hasInlineError"] as? Bool == true
                                let failureKind: FailureKind = (viewMode == .source) ? .source : .renderer
                                // Promote staged scope ONLY if the renderer mounted its inline error surface for it;
                                // otherwise discard staged scope so previous controls stay intact (H9-10, H14-23).
                                if hasInlineError {
                                    self.commitDOMGeneration(feedbackGeneration)
                                } else {
                                    self.discardStagedGeneration(feedbackGeneration)
                                }
                                if !hasInlineError || !self.errorRegistry.hasRendererIncident(kind: failureKind) {
                                    self.showFailure(failureKind)
                                }
                                for cb in ownedCompletions { cb(false) }
                                return
                            }
                            // Require an explicit positive terminal `completed` status before advancing
                            // committed state; reject empty, missing, pending, or unknown replies (H22-07).
                            guard status == "completed" else {
                                self.lastRenderedFeatures = nil
                                self.pendingDeferredPDFExportRequest = nil
                                self.starReminder?.pauseForRendererLoss()
                                self.discardStagedGeneration(feedbackGeneration)
                                os_log("JS renderer returned unverified render status: %{public}@", log: self.logger, type: .error, status ?? "nil")
                                self.showFailure(viewMode == .source ? .source : .renderer, recoveryTitle: "Reload Preview", recovery: { [weak self] in
                                    self?.retryPreview()
                                })
                                for cb in ownedCompletions { cb(false) }
                                return
                            }
                            self.commitDOMGeneration(feedbackGeneration)
                            self.committedDOMFileURL = fileURL
                            // Reflect whether this render actually sent `documentId` into JS so a
                            // canonical lookup that finished mid-render still binds the mounted page (H28-06).
                            self.committedDOMCanonicalPath = effectiveCanonicalPath
                            self.committedDOMGeneration = feedbackGeneration
                            self.isDOMMountedForCurrentURL = (self.currentFileURL == fileURL)
                            self.lastCommittedContentByURL = (url: fileURL, content: content)
                            if fileURL?.pathExtension.lowercased() == "tsv" {
                                // H35-08: Source View renders the entire captured TSV string inside `<pre>`,
                                // so its completeness depends solely on captured byte truncation, not the
                                // 1,000-row Preview table layout cap.
                                if viewMode == .source {
                                    self.lastCommittedTSVCompleteness = capturedTruncated ? .limited : .complete
                                } else {
                                    self.lastCommittedTSVCompleteness = CLIErrorGuidance.evaluateTSVCompleteness(
                                        statusValue: value,
                                        evaluationError: nil,
                                        byteTruncated: capturedTruncated
                                    )
                                }
                            } else {
                                self.lastCommittedTSVCompleteness = .complete
                            }
                            self.lastCommittedNativeGeneration = capturedRequestedGen
                            self.activeThemeTimeoutWorkItem?.cancel()
                            self.activeThemeTimeoutWorkItem = nil
                            self.themeUpdateSequence &+= 1
                            self.inFlightThemeTarget = nil
                            self.requestedThemeTarget = nil
                            self.themeSyncFailed = false
                            self.lastAppliedThemeTarget = ResolvedThemeTarget(mode: appearanceMode, resolvedTheme: capturedTheme)
                            // H9-08 & H34-06: Adopt the effective/restored zoom from this render ONLY
                            // when no user zoom interaction happened since render start, so zooming
                            // during a slow render is never reverted before a deferred PDF export.
                            if let magnifying = webView as? NativeMagnifyingWebView {
                                let returnedZoom = ((value as? [String: Any])?["effectiveZoom"] as? NSNumber)?.doubleValue
                                if let rz = returnedZoom, rz.isFinite, rz > 0 {
                                    magnifying.adoptRenderSnapshotZoom(CGFloat(rz), capturedUserZoomRevision: capturedUserZoomRevision)
                                } else if let snapshotZoom = renderedSnapshotZoom {
                                    magnifying.adoptRenderSnapshotZoom(CGFloat(snapshotZoom), capturedUserZoomRevision: capturedUserZoomRevision)
                                }
                            }
                            // Only retire `.reload` notices when this disk reload's read generation supersedes the latest read
                            // so a slow older reload A cannot clear a newer failed reload B's notice or toast success (H12, H5-04).
                            // Always preserve active feedback fallback overlays (`isFallbackOverlay`) until dismissed (H12-09).
                            let retiredKinds = RenderExecutionPolicy.retiredNoticeKindsOnRenderCommit(
                                isDiskReload: effectiveIsDiskReload,
                                readGeneration: effectiveReadGeneration,
                                latestReadGeneration: self.requestedReadGeneration
                            )
                            for notice in webView.subviews.compactMap({ $0 as? IncidentNotice })
                                where !notice.isFallbackOverlay
                                    && (retiredKinds.contains(notice.failureKind)
                                        || ([.exportHTML, .exportPDF].contains(notice.failureKind) && notice.hasRenderingBlocker)) {
                                notice.removeFromSuperview()
                            }
                            // H32-05, R43 Host F-07 & R61 H-F06: When a same-file reload promotes a
                            // new incident scope while an ordinary terminal PDF export retry notice
                            // remains visible, keep its frozen diagnostics intact and update its
                            // primary button to "Export Again" — NEVER relabel notices whose
                            // recovery performs a non-export action (e.g. Open in Editor, Save As…,
                            // Reload Preview), preserved-copy rescue notices, or commit-waiting banners!
                            for notice in webView.subviews.compactMap({ $0 as? IncidentNotice })
                                where !notice.isFallbackOverlay
                                    && notice.failureKind == .exportPDF
                                    && notice.relabelsAsExportAgainOnSameFileReload
                                    && !(notice.noticeGroupKey?.hasPrefix(Self.preservedConflictNoticeGroupPrefix) ?? false)
                                    && !(notice.noticeGroupKey?.hasPrefix("pdf-commit-") ?? false)
                                    && notice.incidentScope != self.errorRegistry.scope {
                                notice.updateRecoveryTitleKey("Export Again")
                            }
                            self.starReminder?.rendered()
                            self.usage.rendered()
                            if let fileURL {
                                if let boundCanonical = effectiveCanonicalPath {
                                    ReadingJourneyBridge.restore(webView, canonicalPath: boundCanonical)
                                    let claimedExplicitPosition = self.applyPendingPosition(in: webView, for: fileURL, canonicalPath: boundCanonical)
                                    if claimedExplicitPosition {
                                        self.userInteractedReadingGeneration = feedbackGeneration
                                        self.pendingDeferredColdReadingRestore = false
                                    } else if self.pendingDeferredColdReadingRestore
                                        || self.appliedReadingSnapshotGeneration != feedbackGeneration {
                                        self.applyDeferredColdReadingSnapshotIfEligible()
                                    }
                                    self.replayPendingReadingJourneyNavigationIfReady(
                                        in: webView,
                                        for: fileURL,
                                        canonicalPath: boundCanonical,
                                        generation: feedbackGeneration
                                    )
                                } else if let lateCanonical = self.currentCanonicalFilePath {
                                    // Canonical path resolved while JS was rendering: bind it now (H28-06).
                                    self.bindResolvedCanonicalPathToCurrentRender(lateCanonical, for: fileURL, in: webView)
                                } else {
                                    // H28-05 & H35-01: Never call synchronous `ReadingJourneyStore.path(url)`
                                    // on the main thread when finishing an uncached render (in either Source
                                    // or Preview mode, including slow TSV path lookups)! `applyPendingPosition`
                                    // with `canonicalPath: nil` uses `allowBlockingResolve: false`, and late
                                    // identity binding restores reading history once the async lookup completes.
                                    self.applyPendingPosition(in: webView, for: fileURL, canonicalPath: nil)
                                }
                            }
                            ReadingJourneyBridge.update(webView)
                            self.flushPendingToggleSearchIfReady(in: webView)
                            let reloadOutcome: Bool? = (effectiveIsDiskReload && effectiveReadGeneration < self.requestedReadGeneration) ? nil : true
                            for cb in ownedCompletions { cb(reloadOutcome) }
                            self.resumeDeferredPDFExportIfReady()
                        }
                    }
                }
            }
        }

        /// Binds an asynchronously resolved canonical path onto a still-current mounted render
        /// (e.g., an uncached Source render that mounted before storage answered) so native Back
        /// navigation, reading-state saves, and deferred history restores work without blocking
        /// the main thread (`H28-05`, `H28-06`).
        internal func bindResolvedCanonicalPathToCurrentRender(
            _ canonicalPath: String,
            for fileURL: URL,
            in webView: WKWebView
        ) {
            guard currentWebView === webView,
                  currentFileURL == fileURL,
                  committedDOMFileURL == fileURL,
                  isDOMMountedForCurrentURL,
                  let boundGeneration = committedDOMGeneration,
                  !boundGeneration.isEmpty else {
                return
            }
            if let inFlight = inFlightLateCanonicalBind,
               inFlight.generation == boundGeneration,
               inFlight.canonicalPath == canonicalPath {
                return
            }
            let docID = ReadingJourneyStore.documentID(canonicalPath: canonicalPath)
            let savedState = ReadingJourneyStore.shared.state(canonicalPath: canonicalPath)
            let savedObj = savedState?.object
            bindReadingIdentityEvaluatorForTesting?(docID, boundGeneration, savedObj)
            // H32-04 & R62 H-F03: Always pass `saved` (using NSNull() when no saved state exists)
            // and call `bindReadingDocumentIdentityWithResult` so Swift receives the renderer's
            // exact position/zoom decision (including `preservedUserViewport`) and never runs a
            // second plain `restoreReadingState` that undoes an early deliberate user scroll.
            inFlightLateCanonicalBind = (boundGeneration, canonicalPath)
            let handleBindOutcome: (Result<Any, Error>) -> Void = { [weak self, weak webView] result in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.inFlightLateCanonicalBind?.generation == boundGeneration
                        && self.inFlightLateCanonicalBind?.canonicalPath == canonicalPath {
                        self.inFlightLateCanonicalBind = nil
                    }
                    guard let webView,
                          self.currentWebView === webView,
                          self.currentFileURL == fileURL,
                          self.committedDOMFileURL == fileURL,
                          self.isDOMMountedForCurrentURL,
                          self.committedDOMGeneration == boundGeneration else {
                        return
                    }
                    let bound: Bool
                    let hadSavedState: Bool
                    let preservedUserViewport: Bool
                    let appliedZoom: Bool
                    switch result {
                    case .success(let value):
                        if let dict = value as? [String: Any] {
                            bound = (dict["bound"] as? Bool) == true
                            hadSavedState = (dict["hadSavedState"] as? Bool) ?? (savedObj != nil)
                            preservedUserViewport = (dict["preservedUserViewport"] as? Bool) == true
                            appliedZoom = (dict["appliedZoom"] as? Bool) == true
                        } else {
                            bound = (value as? Bool) == true
                            hadSavedState = (savedObj != nil)
                            preservedUserViewport = false
                            appliedZoom = false
                        }
                    case .failure(let error):
                        bound = false
                        hadSavedState = false
                        preservedUserViewport = false
                        appliedZoom = false
                        os_log("Late reading identity bind failed: %{public}@", log: self.logger, type: .error, error.localizedDescription)
                    }
                    self.lastLateReadingIdentityBindResultForTesting = (boundGeneration, bound)
                    if bound {
                        self.committedDOMCanonicalPath = canonicalPath
                        self.stagedDOMCanonicalPathByGeneration[boundGeneration] = canonicalPath
                        ReadingJourneyBridge.restore(webView, canonicalPath: canonicalPath)
                        let claimedExplicitPosition = self.applyPendingPosition(in: webView, for: fileURL, canonicalPath: canonicalPath)
                        if claimedExplicitPosition {
                            self.userInteractedReadingGeneration = boundGeneration
                            self.appliedReadingSnapshotGeneration = boundGeneration
                            self.pendingDeferredColdReadingRestore = false
                            self.appliedProvisionalInitialZoom = false
                        } else if preservedUserViewport {
                            // User already scrolled deliberately before canonical identity arrived:
                            // preserve the user's viewport and do NOT issue a fallback restore.
                            self.userInteractedReadingGeneration = boundGeneration
                            self.appliedReadingSnapshotGeneration = boundGeneration
                            self.pendingDeferredColdReadingRestore = false
                        } else if hadSavedState {
                            // The supplied snapshot was handled directly by `bindReadingDocumentIdentityWithResult`.
                            self.appliedReadingSnapshotGeneration = boundGeneration
                            self.pendingDeferredColdReadingRestore = false
                            self.appliedProvisionalInitialZoom = false
                            if appliedZoom, let zoom = savedState?.zoom {
                                (webView as? NativeMagnifyingWebView)?.adoptRenderSnapshotZoom(
                                    CGFloat(zoom),
                                    capturedUserZoomRevision: self.renderStartUserZoomRevisionForReading
                                )
                            }
                        } else if self.pendingDeferredColdReadingRestore
                            || self.appliedReadingSnapshotGeneration != boundGeneration {
                            self.applyDeferredColdReadingSnapshotIfEligible()
                        }
                        self.replayPendingReadingJourneyNavigationIfReady(in: webView, for: fileURL, canonicalPath: canonicalPath, generation: boundGeneration)
                        ReadingJourneyBridge.update(webView)
                    } else {
                        _ = self.applyPendingPosition(in: webView, for: fileURL, canonicalPath: canonicalPath)
                        ReadingJourneyBridge.update(webView)
                    }
                }
            }
            if let provider = bindReadingIdentityResultProviderForTesting,
               let synthetic = provider(docID, boundGeneration, savedObj) {
                handleBindOutcome(.success(synthetic))
                return
            }
            let jsArgs: [String: Any] = [
                "docId": docID,
                "generation": boundGeneration,
                "saved": savedObj ?? NSNull(),
            ]
            webView.callAsyncJavaScript(
                """
                if (typeof window.bindReadingDocumentIdentityWithResult === 'function') {
                    return window.bindReadingDocumentIdentityWithResult(docId, generation, saved);
                }
                const bound = !!(window.bindReadingDocumentIdentity?.(docId, generation, saved));
                return { bound, hadSavedState: !!saved, appliedPosition: false, preservedUserViewport: false, appliedZoom: false };
                """,
                arguments: jsArgs,
                in: nil,
                in: .page,
                completionHandler: handleBindOutcome
            )
        }

        private func dispatchNextThemeUpdate(in webView: WKWebView) {
            guard let target = requestedThemeTarget else { return }
            if lastAppliedThemeTarget == target {
                requestedThemeTarget = nil
                let completions = pendingThemeReloadCompletions
                pendingThemeReloadCompletions.removeAll()
                for cb in completions { cb(true) }
                resumeDeferredPDFExportIfReady()
                return
            }
            activeThemeTimeoutWorkItem?.cancel()
            activeThemeTimeoutWorkItem = nil
            themeUpdateSequence &+= 1
            let capturedSeq = themeUpdateSequence
            inFlightThemeTarget = target
            let themeJS = RenderExecutionPolicy.updateThemeJavaScript(for: target.mode)
            // Arm a native deadline keyed by `themeUpdateSequence` so a stalled JS theme callback
            // never locks export gates or queues subsequent theme changes indefinitely (H12-07).
            let themeDeadline = themeTimeoutForTesting ?? 10.0
            let timeoutItem = DispatchWorkItem { [weak self, weak webView] in
                guard let self, self.themeUpdateSequence == capturedSeq else { return }
                self.activeThemeTimeoutWorkItem = nil
                // Bump sequence so any late JS callback from the stalled theme update is ignored.
                self.themeUpdateSequence &+= 1
                self.inFlightThemeTarget = nil
                self.requestedThemeTarget = nil
                // Invalidate fast-path cache and mark theme uncommitted for export until a full render or
                // subsequent theme update succeeds so stale-theme HTML cannot be exported (H12-07, H13-07).
                self.lastAppliedThemeTarget = nil
                self.lastRenderedFeatures = nil
                self.themeSyncFailed = true
                self.pendingDeferredPDFExportRequest = nil
                let completions = self.pendingThemeReloadCompletions
                self.pendingThemeReloadCompletions.removeAll()
                if webView != nil {
                    self.showFailure(.renderer, reason: .operationFailed, stage: "timeout", recoveryTitle: "Reload", recovery: { [weak self] in
                        self?.retryPreview()
                    })
                }
                for cb in completions { cb(false) }
            }
            activeThemeTimeoutWorkItem = timeoutItem
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, themeDeadline), execute: timeoutItem)

            let evaluator: (String, @escaping (Any?, Error?) -> Void) -> Void = themeJavaScriptEvaluatorForTesting ?? { js, cb in
                webView.evaluateJavaScript(js, completionHandler: cb)
            }
            evaluator(themeJS) { [weak self, weak webView] _, error in
                guard let self,
                      self.themeUpdateSequence == capturedSeq,
                      let webView,
                      (self.currentWebView === webView || self.themeJavaScriptEvaluatorForTesting != nil) else { return }
                if self.activeThemeTimeoutWorkItem === timeoutItem {
                    self.activeThemeTimeoutWorkItem = nil
                }
                timeoutItem.cancel()
                self.inFlightThemeTarget = nil
                if let error {
                    let nsError = error as NSError
                    os_log("JS updateTheme error (domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                    if let latest = self.requestedThemeTarget, latest != target {
                        self.dispatchNextThemeUpdate(in: webView)
                        return
                    }
                    self.requestedThemeTarget = nil
                    self.lastAppliedThemeTarget = nil
                    self.lastRenderedFeatures = nil
                    self.themeSyncFailed = true
                    self.pendingDeferredPDFExportRequest = nil
                    let completions = self.pendingThemeReloadCompletions
                    self.pendingThemeReloadCompletions.removeAll()
                    self.showFailure(.renderer, error: error, recoveryTitle: "Reload", recovery: { [weak self] in self?.retryPreview() })
                    for cb in completions { cb(false) }
                    return
                }
                self.themeSyncFailed = false
                self.lastAppliedThemeTarget = target
                if let latest = self.requestedThemeTarget, latest != target {
                    self.dispatchNextThemeUpdate(in: webView)
                    return
                }
                self.requestedThemeTarget = nil
                let completions = self.pendingThemeReloadCompletions
                self.pendingThemeReloadCompletions.removeAll()
                for cb in completions { cb(true) }
                self.resumeDeferredPDFExportIfReady()
            }
        }

        /// Single helper retiring BOTH the staged error scope and its `stagedDOMFileURLByGeneration`
        /// metadata entry so repeated uncommitted failures never accumulate entries (H14-23).
        private func discardStagedGeneration(_ generation: String) {
            errorRegistry.discardStagedDocument(generation: generation)
            stagedDOMFileURLByGeneration.removeValue(forKey: generation)
            stagedDOMCanonicalPathByGeneration.removeValue(forKey: generation)
            let activeScope = errorRegistry.scope.uuidString
            if stagedDOMFileURLByGeneration.count > 8 {
                stagedDOMFileURLByGeneration = stagedDOMFileURLByGeneration.filter { $0.key == activeScope }
                stagedDOMCanonicalPathByGeneration = stagedDOMCanonicalPathByGeneration.filter { $0.key == activeScope }
            }
        }

        internal var stagedDOMFileURLCountForTesting: Int { stagedDOMFileURLByGeneration.count }

        /// Promotes a staged feedback scope once the replacement DOM commits (H9-10, H13-05, H14-23, H21-11).
        private func commitDOMGeneration(_ generation: String) {
            let promoted = errorRegistry.commitStagedDocument(generation: generation)
            if let stagedURL = stagedDOMFileURLByGeneration.removeValue(forKey: generation) {
                let stagedCanonical = stagedDOMCanonicalPathByGeneration.removeValue(forKey: generation)
                committedDOMFileURL = stagedURL
                committedDOMCanonicalPath = stagedCanonical
                committedDOMGeneration = generation
                isDOMMountedForCurrentURL = (currentFileURL == stagedURL)
                if let webView = currentWebView,
                   let canonical = committedDOMCanonicalPath,
                   let mountedURL = committedDOMFileURL {
                    replayPendingReadingJourneyNavigationIfReady(in: webView, for: mountedURL, canonicalPath: canonical, generation: generation)
                }
            }
            if promoted {
                stagedDOMFileURLByGeneration.removeAll()
                stagedDOMCanonicalPathByGeneration.removeAll()
                diagramExportBridge.retireNotices(forScopeChangedTo: generation)
            }
        }

        /// Exposes the theme fast-path state machine for deterministic Light -> Dark -> Light regression tests (H8-03, B9-06).
        internal func seedCommittedRenderForThemeTesting(webView: WKWebView, content: String, fileURL: URL?, appearanceMode: AppearanceMode, resolvedTheme: String) {
            isWebViewLoaded = true
            currentFileURL = fileURL
            committedDOMFileURL = fileURL
            committedDOMCanonicalPath = currentCanonicalFilePath
            committedDOMGeneration = errorRegistry.scope.uuidString
            isDOMMountedForCurrentURL = true
            themeSyncFailed = false
            lastRenderedContent = content
            lastCommittedContentByURL = (url: fileURL, content: content)
            lastRenderedFileURL = fileURL
            lastViewMode = .preview
            requestedAppearanceMode = appearanceMode
            lastAppearanceMode = appearanceMode
            lastRenderedTruncated = false
            modelIsTruncated = false
            diskIsTruncated = nil
            requestedNativeGeneration = max(1, requestedNativeGeneration)
            lastCommittedNativeGeneration = requestedNativeGeneration
            let currentUILanguage = appearancePreferences.cachedUILanguage
            lastRenderedFeatures = RenderFeatureConfiguration(
                fontSize: lastBaseFontSize,
                mermaid: lastEnableMermaid,
                katex: lastEnableKatex,
                emoji: lastEnableEmoji,
                typst: lastEnableTypst,
                codeTheme: lastCodeHighlightTheme,
                uiLanguage: currentUILanguage
            )
            lastCollapseBlockquotesByDefault = false
            lastShowLineNumbers = false
            lastShowCopyButtons = true
            renderingPositionContent = false
            lastAppliedThemeTarget = ResolvedThemeTarget(mode: appearanceMode, resolvedTheme: resolvedTheme)
            requestedThemeTarget = nil
            inFlightThemeTarget = nil
        }

        internal var hasInFlightThemeUpdateForTesting: Bool { inFlightThemeTarget != nil || requestedThemeTarget != nil }
        internal var hasPendingThemeUpdateForTesting: Bool { hasPendingThemeUpdate }
        internal var lastCommittedContentForTesting: (url: URL?, content: String)? { lastCommittedContentByURL }
        internal func stageDocumentScopeForTesting() -> String { errorRegistry.stageDocument() }
        internal var currentScopeForTesting: UUID { errorRegistry.scope }
        internal func handleDOMCommittedForTesting(generation: String) { commitDOMGeneration(generation) }

        internal var appliedThemeForTesting: (mode: AppearanceMode, resolvedTheme: String)? {
            lastAppliedThemeTarget.map { ($0.mode, $0.resolvedTheme) }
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
                    let nsError = error as NSError
                    os_log("🔴 scrollToAnchor failed (domain=%{public}@ code=%ld)", log: self?.logger ?? .default, type: .error, nsError.domain, nsError.code)
                } else {
                    os_log("🟢 scrollToAnchor: %{private}@", log: self?.logger ?? .default, type: .default, anchor)
                }
            }
        }
        
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            guard webView === currentWebView else { return }
            if activeRendererNavigation == nil, let navigation {
                trackRendererNavigation(navigation)
            }
            os_log("WebView didStartProvisionalNavigation", log: logger, type: .debug)
        }
        
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard webView === currentWebView, isCurrentRendererNavigation(navigation, error: error) else { return }
            let nsError = error as NSError
            activeRendererNavigation = nil
            hasExplicitNavigationObject = false
            pendingDeferredPDFExportRequest = nil
            starReminder?.pauseForRendererLoss()
            usage.pauseForRendererLoss()
            cancelRendererTimeout()
            os_log("WebView didFail navigation (domain=%{public}@ code=%ld)", log: logger, type: .error, nsError.domain, nsError.code)
            if pendingToggleSearchWhileLoading {
                pendingToggleSearchWhileLoading = false
                pendingToggleSearchURL = nil
                showFailure(.search, error: error, recoveryTitle: "Reload Preview", recovery: { [weak self] in
                    self?.retryPreview()
                }, noticeGroupKey: Self.findNoticeGroupKey)
            }
            showFailure(.renderer, error: error)
        }
        
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard webView === currentWebView, isCurrentRendererNavigation(navigation, error: error) else { return }
            let nsError = error as NSError
            activeRendererNavigation = nil
            hasExplicitNavigationObject = false
            pendingDeferredPDFExportRequest = nil
            starReminder?.pauseForRendererLoss()
            usage.pauseForRendererLoss()
            cancelRendererTimeout()
            os_log("WebView didFailProvisionalNavigation (domain=%{public}@ code=%ld)", log: logger, type: .error, nsError.domain, nsError.code)
            if pendingToggleSearchWhileLoading {
                pendingToggleSearchWhileLoading = false
                pendingToggleSearchURL = nil
                showFailure(.search, error: error, recoveryTitle: "Reload Preview", recovery: { [weak self] in
                    self?.retryPreview()
                }, noticeGroupKey: Self.findNoticeGroupKey)
            }
            showFailure(.renderer, error: error)
        }
        
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            exportInvalidationVersion.next()
            activeRendererNavigation = nil
            hasExplicitNavigationObject = false
            cancelRendererTimeout()
            isWebViewLoaded = false
            // Invalidate in-flight render/theme generations, mounted DOM identity, active diagram work,
            // cancel analysis, retire staged scope, and settle owned reload callbacks so a late result
            // or stale action cannot bind to a dead renderer (H11-08, H22-08).
            invalidateInFlightRendererWork(retireStagedScope: true, invalidateMountedDOM: true)
            // H23-06: Preserve any PDF-deferred or queued render request (with its original sequence,
            // view mode, content, and reload callbacks) and force a full render on recovery instead of
            // stamping stale `lastRenderedContent` with a higher sequence that would displace it!
            if var deferred = deferredRenderAfterPDFExport {
                deferred.forceFullRender = true
                deferredRenderAfterPDFExport = deferred
            }
            // R51 Host F-02: Cancel any active PDF prepare/print attempt immediately using detached
            // settlement semantics so the dead WebView is never rendered into, the destination ticket
            // settles once, `isExportingPDF` and cancel handles clear immediately (enabling Export
            // Again right after recovery), and any PDF-deferred render is promoted into
            // `pendingRenderRequest` for the replacement WebContent process.
            if let cancelPrepare = activePDFPrepareCancel {
                activePDFPrepareCancel = nil
                cancelPrepare.cancel(.webContentTermination)
            }
            if let cancelPrint = activePDFPrintCancel {
                activePDFPrintCancel = nil
                cancelPrint.cancel(.webContentTermination)
            }
            if var pending = pendingRenderRequest {
                pending.forceFullRender = true
                pendingRenderRequest = pending
            } else if deferredRenderAfterPDFExport == nil && !lastRenderedContent.isEmpty {
                let retained = lastRenderedContent
                enqueuePendingRender(PendingRenderRequest(
                    webView: webView,
                    content: retained,
                    fileURL: currentFileURL,
                    viewMode: lastViewMode,
                    appearanceMode: lastAppearanceMode,
                    baseFontSize: lastBaseFontSize,
                    enableMermaid: lastEnableMermaid,
                    enableKatex: lastEnableKatex,
                    enableEmoji: lastEnableEmoji,
                    enableTypst: lastEnableTypst,
                    codeHighlightTheme: lastCodeHighlightTheme,
                    collapseBlockquotesByDefault: lastCollapseBlockquotesByDefault,
                    showLineNumbers: lastShowLineNumbers,
                    showCopyButtons: lastShowCopyButtons,
                    nativeToolbarWidth: lastNativeToolbarWidth,
                    forceFullRender: true,
                    isDiskReload: false,
                    readGeneration: requestedReadGeneration,
                    reloadCompletions: []
                ))
            }
            // Pause both usage and StarReminder so an error surface never accrues reading days (H20, H5-26).
            starReminder?.pauseForRendererLoss()
            usage.pauseForRendererLoss()
            os_log("🔴 WebView WebContent process terminated!", log: logger, type: .error)
            showFailure(.renderer)
        }
        
        @discardableResult
        internal func routeDiagramActionBody(_ body: Any, webView: WKWebView?) -> Bool {
            // Bind diagram actions and their completion checks strictly to the live loaded WebView
            // and currently mounted DOM URL and generation so renderer loss or document switch never
            // routes events from a dead or stale DOM (H21-11, H22-08).
            guard isWebViewLoaded,
                  isDOMMountedForCurrentURL,
                  committedDOMFileURL == currentFileURL,
                  let webView,
                  currentWebView === webView else { return false }
            let mountedURL = committedDOMFileURL
            let generation = committedDOMGeneration ?? errorRegistry.scope.uuidString
            guard errorRegistry.scope.uuidString == generation,
                  let request = DiagramExportRequest.decode(body, generation: generation) else { return false }
            diagramExportBridge.handleRequest(
                request,
                webView: webView,
                generation: generation,
                fileURL: mountedURL,
                quickLook: false,
                isCurrent: { [weak self, weak webView] in
                    guard let self, let webView else { return false }
                    return self.isWebViewLoaded
                        && self.currentWebView === webView
                        && self.isDOMMountedForCurrentURL
                        && self.committedDOMFileURL == mountedURL
                        && self.currentFileURL == mountedURL
                        && (self.committedDOMGeneration ?? self.errorRegistry.scope.uuidString) == generation
                        && self.errorRegistry.scope.uuidString == generation
                },
                reload: { [weak self] in self?.reloadOrRetryCurrentDocument() }
            )
            return true
        }

        private func replayPendingReadingJourneyNavigationIfReady(
            in webView: WKWebView,
            for fileURL: URL,
            canonicalPath: String,
            generation: String
        ) {
            let expectedDocID = ReadingJourneyStore.documentID(canonicalPath: canonicalPath)
            if let pendingSave = pendingReadingJourneySave {
                pendingReadingJourneySave = nil
                if pendingSave.url == fileURL && pendingSave.generation == generation {
                    var updatedSave = pendingSave.body
                    updatedSave["documentId"] = expectedDocID
                    ReadingJourneyBridge.handleBody(
                        updatedSave,
                        webView: webView,
                        url: fileURL,
                        canonicalPath: canonicalPath,
                        generation: generation,
                        allowNavigation: true,
                        allowSynchronousPathResolution: false
                    )
                }
            }
            if let pending = pendingReadingJourneyNavigation {
                pendingReadingJourneyNavigation = nil
                if pending.url == fileURL && pending.generation == generation {
                    var updatedBody = pending.body
                    updatedBody["documentId"] = expectedDocID
                    ReadingJourneyBridge.handleBody(
                        updatedBody,
                        webView: webView,
                        url: fileURL,
                        canonicalPath: canonicalPath,
                        generation: generation,
                        allowNavigation: true,
                        allowSynchronousPathResolution: false
                    )
                }
            }
            if let pendingNative = pendingNativeReadingNavigation {
                pendingNativeReadingNavigation = nil
                if pendingNative.url == fileURL && (pendingNative.generation == nil || pendingNative.generation == generation) {
                    ReadingJourneyBridge.update(webView)
                    if let hook = readingHistoryNavigatorForTesting {
                        hook(pendingNative.direction)
                    } else {
                        webView.evaluateJavaScript(
                            "window.navigateReadingHistory?.(\(pendingNative.direction))",
                            completionHandler: nil
                        )
                    }
                }
            }
        }

        @discardableResult
        internal func routeReadingJourneyBody(_ body: Any, webView: WKWebView?) -> Bool {
            // Ignore document-scoped reading-position events when renderer is lost or new URL has no
            // matching mounted DOM (H21-11, H22-08).
            guard isWebViewLoaded,
                  isDOMMountedForCurrentURL,
                  committedDOMFileURL == currentFileURL,
                  (webView == nil || currentWebView === webView) else { return false }
            let generation = committedDOMGeneration ?? errorRegistry.scope.uuidString
            guard errorRegistry.scope.uuidString == generation else { return false }
            let resolvedCanonical = committedDOMCanonicalPath ?? currentCanonicalFilePath
            // R41 F-09: Never perform synchronous symlink resolution on the main thread in the
            // host bridge; buffer navigation/save requests while canonical identity is still resolving.
            if resolvedCanonical == nil,
               let url = committedDOMFileURL,
               let dict = body as? [String: Any],
               dict["generation"] as? String == generation,
               let action = dict["action"] as? String {
                if action == "navigate" {
                    pendingReadingJourneyNavigation = (body: dict, generation: generation, url: url)
                    return true
                }
                if action == "save" {
                    pendingReadingJourneySave = (body: dict, generation: generation, url: url)
                    return true
                }
            }
            let hasPendingRestoreSnapshot = (
                appliedReadingSnapshotGeneration != generation
                    && userInteractedReadingGeneration != generation
                    && (resolvedCanonical.flatMap { ReadingJourneyStore.shared.state(canonicalPath: $0) } != nil)
            )
            let outcome = ReadingJourneyBridge.handleBody(
                body,
                webView: webView,
                url: committedDOMFileURL,
                canonicalPath: resolvedCanonical,
                generation: generation,
                allowNavigation: true,
                suppressAutomaticSave: hasPendingRestoreSnapshot,
                allowSynchronousPathResolution: false
            )
            if outcome.isUserInteraction {
                userInteractedReadingGeneration = generation
                pendingDeferredColdReadingRestore = false
            }
            return true
        }

        @discardableResult
        internal func configureColdOpenReadingStateForTesting(
            webView: NativeMagnifyingWebView,
            fileURL: URL,
            canonicalPath: String?,
            appliedSnapshot: Bool = false
        ) -> String {
            let gen = errorRegistry.beginDocument()
            currentWebView = webView
            isWebViewLoaded = true
            isDOMMountedForCurrentURL = true
            renderingPositionContent = false
            currentFileURL = fileURL
            committedDOMFileURL = fileURL
            currentCanonicalFilePath = canonicalPath
            committedDOMCanonicalPath = canonicalPath
            committedDOMGeneration = gen
            appliedReadingSnapshotGeneration = appliedSnapshot ? gen : nil
            userInteractedReadingGeneration = nil
            activeExplicitPositionNavigationSequence = nil
            renderStartUserZoomRevisionForReading = (webView as? NativeMagnifyingWebView)?.userZoomRevision ?? 0
            pendingDeferredColdReadingRestore = false
            return gen
        }

        internal func triggerReadingJourneyChangedForTesting() {
            updateReadingJourney()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard RendererBridgePolicy.accepts(message) else { return }
            if message.name == "domCommitted" {
                if let body = message.body as? [String: Any],
                   let generation = body["generation"] as? String, !generation.isEmpty {
                    commitDOMGeneration(generation)
                }
                return
            }
            if message.name == "diagramAction" {
                _ = routeDiagramActionBody(message.body, webView: message.webView)
                return
            }
            if message.name == "readingJourney" {
                _ = routeReadingJourneyBody(message.body, webView: message.webView)
                return
            }
            // R41 F-10: Use cached showCopyButtons so blockCopy never stalls on preference I/O.
            if message.name == "blockCopy" { blockCopyBridge.handle(message, generation: errorRegistry.scope.uuidString, enabled: appearancePreferences.cachedRenderPreferencesSnapshot().showCopyButtons); return }
            if message.name == "errorFeedback" { errorRegistry.handle(message.body); return }
            if message.name == "logger", let body = message.body as? String {
                os_log("JS Log: %{private}@", log: logger, type: .debug, body)
                
                if body == "rendererReady" {
                    cancelRendererTimeout()
                    activeRendererNavigation = nil
                    hasExplicitNavigationObject = false
                    os_log("Coordinator: Renderer Handshake Received!", log: logger, type: .default)
                    if !isWebViewLoaded {
                        isWebViewLoaded = true
                        if let webView = message.webView as? NativeMagnifyingWebView {
                            applyInitialZoomAtRendererReady(in: webView)
                        }
                        flushPendingRender()
                        if pendingRenderRequest == nil, let webView = message.webView ?? currentWebView {
                            flushPendingToggleSearchIfReady(in: webView)
                        }
                    }
                }
            } else if message.name == "readingToolsLayout" {
                let inset = ReadingToolbarLayout.trailingInset(body: message.body, zoom: 1)
                // H29-20: Deliver trailing inset directly to this scene's callback and scope the
                // notification `object` to the originating WKWebView so untitled windows or
                // duplicate views of the same URL never overwrite each other's toolbar spacing!
                onReadingToolsTrailingInsetChanged?(inset)
                NotificationCenter.default.post(
                    name: ReadingToolbarLayout.notification,
                    object: message.webView ?? currentWebView,
                    userInfo: ["inset": inset]
                )
            } else if message.name == "linkClicked", let href = message.body as? String {
                os_log("🔵 Link clicked from JS: %{private}@", log: logger, type: .default, href)
                handleLinkClick(href: href)
            }
        }
        
        func exportHTML(
            webView: WKWebView,
            expectedScope: UUID? = nil,
            attemptToken: ExportAttemptCancellationToken? = nil,
            completion: @escaping (Result<String, RendererExportFailure>) -> Void
        ) {
            if attemptToken?.isCancelled == true {
                completion(.failure(.documentChanged))
                return
            }
            if themeSyncFailed && !hasInFlightThemeUpdate {
                completion(.failure(.themeSyncFailed))
                return
            }
            // Gate export on the latest requested native render having cleanly committed so an
            // in-flight native image analysis / reload read / deferred render never exports the previous render (H11).
            guard RenderExecutionPolicy.canExportCommittedRender(
                isWebViewLoaded: isWebViewLoaded,
                renderingPositionContent: renderingPositionContent,
                hasPendingRenderRequest: pendingRenderRequest != nil,
                requestedNativeGeneration: requestedNativeGeneration,
                lastCommittedNativeGeneration: lastCommittedNativeGeneration,
                isFileReadInFlight: isFileReadInFlight,
                hasPendingReloadWhileReading: pendingReloadWhileReading,
                hasDeferredRenderAfterPDFExport: deferredRenderAfterPDFExport != nil,
                hasPendingThemeUpdate: hasPendingThemeUpdate
            ) else {
                completion(.failure(.documentChanged))
                return
            }
            let handler = webView.configuration.urlSchemeHandler(forURLScheme: "local-md") as? LocalSchemeHandler
            let frozenSnapshot = handler?.currentAuthorizedResourcesSnapshot()
            let capturedScope = expectedScope ?? errorRegistry.scope
            let capturedURL = currentFileURL
            let capturedGen = requestedNativeGeneration
            let capturedReadGen = requestedReadGeneration
            let capturedThemeSeq = themeUpdateSequence
            let capturedExportInvalidation = exportInvalidationVersion.current
            let invalidationCounter = exportInvalidationVersion
            let customResourceReader = htmlResourceReaderForTesting
            let handlePackageOutcome: (Result<Any, Error>) -> Void = { [weak self, weak webView] outcome in
                guard attemptToken?.isCancelled != true else {
                    completion(.failure(.documentChanged))
                    return
                }
                guard let self, let webView, self.currentWebView === webView else {
                    completion(.failure(.documentChanged))
                    return
                }
                guard self.currentFileURL == capturedURL,
                      self.errorRegistry.scope == capturedScope,
                      self.requestedNativeGeneration == capturedGen,
                      self.lastCommittedNativeGeneration == capturedGen,
                      self.themeUpdateSequence == capturedThemeSeq,
                      !self.hasPendingThemeUpdate,
                      !self.isFileReadInFlight,
                      !self.pendingReloadWhileReading,
                      self.deferredRenderAfterPDFExport == nil,
                      self.requestedReadGeneration == capturedReadGen else {
                    completion(.failure(.documentChanged))
                    return
                }
                if case .failure(let error) = outcome {
                    let nsError = error as NSError
                    os_log("exportHTML JS error (domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                    completion(.failure(.other(error)))
                    return
                }
                guard case .success(let result) = outcome,
                      let decoded = RendererExportPreparation.decode(result) else {
                    completion(.failure(.other(nil)))
                    return
                }
                switch decoded {
                case .mathematics:
                    completion(.failure(.mathematics))
                case .diagram(let engine):
                    completion(.failure(.diagram(engine)))
                case .image(let details):
                    completion(.failure(.image(details)))
                case .frontmatterTruncated:
                    completion(.failure(.frontmatterTruncated))
                case .timeout:
                    completion(.failure(.timeout))
                case .renderFailed:
                    completion(.failure(.renderFailed))
                case .ready(let renderedHTML):
                    guard let html = renderedHTML else {
                        completion(.failure(.other(nil)))
                        return
                    }
                    completion(.success(html))
                case .readyPackage(let package):
                    guard let frozenSnapshot else {
                        if package.slots.contains(where: { $0.required }) {
                            completion(.failure(.missingResource))
                        } else {
                            completion(.success(package.html))
                        }
                        return
                    }
                    guard attemptToken?.isCancelled != true else {
                        completion(.failure(.documentChanged))
                        return
                    }
                    // H19-15 & H33-12: Route assembly through the bounded per-window-replaceable
                    // coordinator, holding the package in a cancellable PayloadBox that drops its
                    // HTML and resource snapshot immediately upon timeout, supersession, or busy reject.
                    let effectiveToken = attemptToken ?? ExportAttemptCancellationToken()
                    let payloadBox = BoundedHTMLAssemblyCoordinator.PayloadBox(package: package, snapshot: frozenSnapshot)
                    let windowKey = ObjectIdentifier(self)
                    BoundedHTMLAssemblyCoordinator.shared.enqueueOrRun(
                        windowKey: windowKey,
                        token: effectiveToken,
                        box: payloadBox,
                        work: { [weak self, weak webView] in
                            guard !effectiveToken.isCancelled,
                                  let (livePackage, liveSnapshot) = payloadBox.take() else {
                                DispatchQueue.main.async { completion(.failure(.documentChanged)) }
                                return
                            }
                            let assembled = HTMLExportAssembler.assemble(
                                package: livePackage,
                                snapshot: liveSnapshot,
                                shouldCancel: {
                                    if effectiveToken.isCancelled { return true }
                                    if !invalidationCounter.isCurrent(capturedExportInvalidation) { return true }
                                    return handler?.currentAuthorizedResourcesSnapshot().generation != liveSnapshot.generation
                                },
                                readResource: customResourceReader
                            )
                            // Recheck view, URL, scope, native generation, and read generation on MainActor after assembly (H11).
                            DispatchQueue.main.async {
                                guard !effectiveToken.isCancelled else {
                                    completion(.failure(.documentChanged))
                                    return
                                }
                                guard let self, let webView,
                                      self.currentWebView === webView,
                                      self.currentFileURL == capturedURL,
                                      self.errorRegistry.scope == capturedScope,
                                      self.requestedNativeGeneration == capturedGen,
                                      self.lastCommittedNativeGeneration == capturedGen,
                                      self.themeUpdateSequence == capturedThemeSeq,
                                      !self.hasPendingThemeUpdate,
                                      !self.isFileReadInFlight,
                                      !self.pendingReloadWhileReading,
                                      self.deferredRenderAfterPDFExport == nil,
                                      self.requestedReadGeneration == capturedReadGen,
                                      invalidationCounter.isCurrent(capturedExportInvalidation) else {
                                    completion(.failure(.documentChanged))
                                    return
                                }
                                completion(assembled)
                            }
                        },
                        onCancelledOrBusy: { busy in
                            DispatchQueue.main.async {
                                if busy {
                                    completion(.failure(.other(NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY)))))
                                } else {
                                    completion(.failure(.documentChanged))
                                }
                            }
                        }
                    )
                }
            }
            if let runner = htmlPackageScriptRunnerForTesting {
                runner(handlePackageOutcome)
            } else {
                webView.callAsyncJavaScript(RendererExportPreparation.htmlPackageScript, arguments: [:], in: nil, in: .page, completionHandler: handlePackageOutcome)
            }
        }
        
        func exportPDF(webView: WKWebView, to destinationURL: URL, fontSize: Double? = nil) {
            exportPDF(webView: webView, to: destinationURL, fontSize: fontSize, expectedOrigin: nil)
        }

        private func exportPDF(
            webView: WKWebView,
            to destinationURL: URL,
            fontSize: Double?,
            expectedOrigin: PDFPanelOriginSnapshot?
        ) {
            guard !isExportingPDF else { return }
            guard webView.window != nil else {
                os_log("exportPDF: webView has no window", log: logger, type: .error)
                return
            }
            let pdfAttemptSeq: UInt64
            if let origin = expectedOrigin {
                pdfAttemptSeq = origin.attemptSequence
            } else {
                nextExportAttemptSequence &+= 1
                pdfAttemptSeq = nextExportAttemptSequence
            }
            if let origin = expectedOrigin {
                guard let originWebView = origin.webView,
                      self.currentWebView === originWebView,
                      originWebView === webView,
                      self.currentFileURL == origin.fileURL,
                      self.errorRegistry.scope == origin.scope,
                      self.requestedNativeGeneration == origin.nativeGen,
                      self.lastCommittedNativeGeneration == origin.nativeGen,
                      self.requestedReadGeneration == origin.readGen,
                      self.themeUpdateSequence == origin.themeSeq else {
                    showFailure(.exportPDF, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportPDF() }, attemptSequence: pdfAttemptSeq, relabelsAsExportAgainOnSameFileReload: true)
                    return
                }
            }
            if themeSyncFailed && !hasInFlightThemeUpdate {
                showFailure(
                    .exportPDF,
                    guidance: "Theme update failed before export. Reload the preview, then export again.",
                    recoveryTitle: "Reload Preview",
                    recovery: { [weak self] in self?.retryPreview() },
                    attemptSequence: pdfAttemptSeq
                )
                return
            }
            // Do not export an older committed render while a newer native analysis/render, deferred render, or disk reload is pending.
            guard RenderExecutionPolicy.canExportCommittedRender(
                isWebViewLoaded: isWebViewLoaded,
                renderingPositionContent: renderingPositionContent,
                hasPendingRenderRequest: pendingRenderRequest != nil,
                requestedNativeGeneration: requestedNativeGeneration,
                lastCommittedNativeGeneration: lastCommittedNativeGeneration,
                isFileReadInFlight: isFileReadInFlight,
                hasPendingReloadWhileReading: pendingReloadWhileReading,
                hasDeferredRenderAfterPDFExport: deferredRenderAfterPDFExport != nil,
                hasPendingThemeUpdate: hasPendingThemeUpdate
            ) else {
                showFailure(.exportPDF, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportPDF() }, attemptSequence: pdfAttemptSeq, relabelsAsExportAgainOnSameFileReload: true)
                return
            }

            isExportingPDF = true
            let captureAttemptID = UUID()
            activePDFCaptureAttemptID = captureAttemptID
            // Reserve a destination ticket bound to the confirmed destination state at save
            // confirmation (BEFORE prepare) so external sentinels and reversed prepares are both
            // handled safely (H11-03, Q22-01).
            let pdfDestinationTicket = DestinationPublicationQueue.shared.reserveTicket(for: destinationURL)
            let resolvedSize = fontSize ?? (appearancePreferences.cachedRenderPreferencesSnapshot().baseFontSize * ((webView as? NativeMagnifyingWebView)?.readingZoom ?? 1))
            let exportScope = errorRegistry.scope
            let exportGen = requestedNativeGeneration
            let exportReadGen = requestedReadGeneration
            let exportThemeSeq = themeUpdateSequence
            let exportFileURL = currentFileURL
            // R43 Host F-11: Capture consistent settings & uiLanguage from the same cached snapshot.
            let capturedPrefs = Self.captureConsistentExportPreferences()
            let frozenSettings = capturedPrefs.settings
            let frozenUILanguage = capturedPrefs.uiLanguage
            let reopenOverride = pdfReopenDocumentForTesting
            let prepareLock = NSLock()
            var prepareSettled = false
            var prepareTimeoutWorkItem: DispatchWorkItem?

            func claimPrepareSettlement() -> Bool {
                prepareLock.lock()
                defer { prepareLock.unlock() }
                guard !prepareSettled else { return false }
                prepareSettled = true
                let t = prepareTimeoutWorkItem
                prepareTimeoutWorkItem = nil
                t?.cancel()
                return true
            }

            // Own the confirmed PDF export through `prepareExport` so closing the window, releasing
            // the coordinator, changing `currentFileURL`, or losing WebContent delivers ONE
            // cancellation/failure for the original scope without touching a dead/switched view (H10-14, R51 Host F-02).
            let cancelDuringPrepare: (PDFCancelReason) -> Void = { [weak self] reason in
                guard claimPrepareSettlement() else { return }
                let outcome: DestinationPublicationQueue.PublicationOutcome = (reason == .webContentTermination) ? .failed : .cancelled
                DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: outcome)
                // On WebContent termination (`isWebViewLoaded == false`), promote any PDF-deferred
                // render into `pendingRenderRequest` for the replacement WebContent process without
                // ever flushing into the dead WebView (H23-06, R51 Host F-02).
                let promoteDeferred = (reason == .webContentTermination)
                self?.clearPDFCaptureOwnership(forAttemptID: captureAttemptID, flushDeferred: promoteDeferred)
                Self.deliverTerminalPDFOutcome(
                    succeeded: false,
                    destinationName: destinationURL.lastPathComponent,
                    expectedFileURL: exportFileURL,
                    exportScope: exportScope,
                    frozenSettings: frozenSettings,
                    frozenUILanguage: frozenUILanguage,
                    attemptSequence: pdfAttemptSeq,
                    coordinator: reason == .webContentTermination ? self : nil,
                    stage: "prepare-export",
                    reopenOriginalDocument: reopenOverride
                )
            }
            activePDFPrepareCancel = (id: captureAttemptID, cancel: cancelDuringPrepare)

            // Native prepare deadline sharing `claimPrepareSettlement` so an unresponsive renderer
            // event loop cannot lock `isExportingPDF` and defer reloads forever (H11-12).
            let prepareTimeoutSeconds = pdfPrepareTimeoutForTesting ?? 20.0
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard claimPrepareSettlement() else { return }
                // Confirmed export failed due to prepare timeout -> propagate `.failed` to quit drain (H15-12).
                DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                guard let self else { return }
                self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                self.showExportBlockerFailure(.exportPDF, blocker: .renderer, stage: "export-timeout", scope: exportScope, attemptSequence: pdfAttemptSeq)
            }
            prepareLock.lock()
            prepareTimeoutWorkItem = timeoutItem
            prepareLock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, prepareTimeoutSeconds), execute: timeoutItem)

            let runPrepare: (@escaping (Result<Any, Error>) -> Void) -> Void = pdfPrepareEvaluatorForTesting ?? { cb in
                webView.callAsyncJavaScript(RendererExportPreparation.pdfScript, arguments: ["fontSize": resolvedSize], in: nil, in: .page, completionHandler: cb)
            }
            runPrepare { [weak self, weak webView] result in
                guard claimPrepareSettlement() else { return }
                guard let self else {
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    Self.deliverTerminalPDFOutcome(
                        succeeded: false,
                        destinationName: destinationURL.lastPathComponent,
                        expectedFileURL: exportFileURL,
                        exportScope: exportScope,
                        frozenSettings: frozenSettings,
                        frozenUILanguage: frozenUILanguage,
                        attemptSequence: pdfAttemptSeq,
                        coordinator: nil,
                        stage: "prepare-export",
                        reopenOriginalDocument: reopenOverride
                    )
                    return
                }
                if self.activePDFPrepareCancel?.id == captureAttemptID {
                    self.activePDFPrepareCancel = nil
                }
                // Require an attached, live document coordinator rather than `window.isVisible` so
                // temporarily hiding or minimizing the window does not silently drop an already-confirmed PDF export (H8-05).
                guard let webView,
                      self.currentWebView === webView,
                      self.currentFileURL == exportFileURL else {
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    Self.deliverTerminalPDFOutcome(
                        succeeded: false,
                        destinationName: destinationURL.lastPathComponent,
                        expectedFileURL: exportFileURL,
                        exportScope: exportScope,
                        frozenSettings: frozenSettings,
                        frozenUILanguage: frozenUILanguage,
                        attemptSequence: pdfAttemptSeq,
                        coordinator: self,
                        captureAttemptID: captureAttemptID,
                        stage: "prepare-export",
                        reopenOriginalDocument: reopenOverride
                    )
                    return
                }
                guard webView.window != nil else {
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    self.showFailure(.exportPDF, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportPDF() }, attemptSequence: pdfAttemptSeq, relabelsAsExportAgainOnSameFileReload: true)
                    return
                }
                guard self.errorRegistry.scope == exportScope,
                      self.requestedNativeGeneration == exportGen,
                      self.lastCommittedNativeGeneration == exportGen,
                      self.themeUpdateSequence == exportThemeSeq,
                      !self.hasPendingThemeUpdate,
                      !self.isFileReadInFlight,
                      !self.pendingReloadWhileReading,
                      self.requestedReadGeneration == exportReadGen else {
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    self.showFailure(.exportPDF, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportPDF() }, attemptSequence: pdfAttemptSeq, relabelsAsExportAgainOnSameFileReload: true)
                    return
                }
                if case .failure(let error) = result {
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    let nsError = error as NSError
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    os_log("exportPDF: failed to prepare print (domain=%{public}@ code=%ld)",
                           log: self.logger, type: .error, nsError.domain, nsError.code)
                    self.showFailure(.exportPDF, error: error, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportPDF() }, attemptSequence: pdfAttemptSeq, relabelsAsExportAgainOnSameFileReload: true)
                    return
                }
                guard case .success(let value) = result, let preparation = RendererExportPreparation.decode(value) else {
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    self.showFailure(.exportPDF, recoveryTitle: "Export Again", recovery: { [weak self] in self?.handleExportPDF() }, attemptSequence: pdfAttemptSeq, relabelsAsExportAgainOnSameFileReload: true)
                    return
                }
                switch preparation {
                case .mathematics:
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    self.showExportBlockerFailure(.exportPDF, blocker: .math, scope: exportScope, attemptSequence: pdfAttemptSeq)
                case .diagram(let engine):
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    self.showExportBlockerFailure(.exportPDF, blocker: DiagramBlockerEngine.failureKind(for: engine), stage: "export-diagram", scope: exportScope, attemptSequence: pdfAttemptSeq)
                case .image(let details):
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    self.showExportBlockerFailure(.exportPDF, blocker: .images, imageDetails: details, stage: "export-image", scope: exportScope, attemptSequence: pdfAttemptSeq)
                case .frontmatterTruncated:
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    let title = self.currentFileURL != nil ? "Open in Editor" : "Save As…"
                    self.showFailure(
                        .exportPDF,
                        guidance: "YAML front matter is too large to export completely. Open the source to reduce it before exporting.",
                        recoveryTitle: title,
                        recovery: { [weak self] in
                            guard let self else { return }
                            if self.currentFileURL != nil { self.handleOpenInExternalEditor() }
                            else { self.saveUntitledDocument() }
                        },
                        attemptSequence: pdfAttemptSeq
                    )
                case .timeout:
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    self.showExportBlockerFailure(.exportPDF, blocker: .renderer, stage: "export-timeout", scope: exportScope, attemptSequence: pdfAttemptSeq)
                case .renderFailed:
                    DestinationPublicationQueue.shared.cancelTicket(pdfDestinationTicket, outcome: .failed)
                    self.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    let reloadTitle = self.currentFileURL != nil ? "Reload" : "Reload Preview"
                    self.showFailure(.renderer, recoveryTitle: reloadTitle, recovery: { [weak self] in self?.reloadOrRetryCurrentDocument() }, attemptSequence: pdfAttemptSeq)
                case .ready, .readyPackage:
                    self.runPrintOperation(
                        webView: webView,
                        to: destinationURL,
                        expectedFileURL: exportFileURL,
                        exportScope: exportScope,
                        frozenSettings: frozenSettings,
                        frozenUILanguage: frozenUILanguage,
                        attemptSequence: pdfAttemptSeq,
                        captureAttemptID: captureAttemptID,
                        destinationTicket: pdfDestinationTicket
                    )
                }
            }
        }

        private func clearPDFCaptureOwnership(forAttemptID attemptID: UUID, flushDeferred: Bool) {
            guard activePDFCaptureAttemptID == attemptID else { return }
            activePDFCaptureAttemptID = nil
            if activePDFPrepareCancel?.id == attemptID {
                activePDFPrepareCancel = nil
            }
            if activePDFPrintCancel?.id == attemptID {
                activePDFPrintCancel = nil
            }
            isExportingPDF = false
            if flushDeferred, let deferred = deferredRenderAfterPDFExport {
                deferredRenderAfterPDFExport = nil
                enqueuePendingRender(deferred)
                if isWebViewLoaded {
                    flushPendingRender()
                }
            }
        }

        private func finishPDFExportLifecycle(forAttemptID attemptID: UUID) {
            clearPDFCaptureOwnership(forAttemptID: attemptID, flushDeferred: true)
        }

        /// Reopens a file-backed document with guided `DocumentOpenSupport` failure recovery
        /// (Choose Another File + contextual report) whenever the original file was moved, removed,
        /// or became unreadable after a detached PDF failure (H13-23).
        internal static func reopenDocumentWithGuidance(_ url: URL) {
            DocumentOpenSupport.resolveForOpeningAsync(url) { result in
                switch result {
                case .failure(let error):
                    DocumentOpenSupport.captureOpenFailureAsync(error, for: url) { incident in
                        let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: url) {
                            NSDocumentController.shared.openDocument(nil)
                        }
                        ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                    }
                case .success(let resolvedURL):
                    let openBlock: (URL, @escaping (Error?) -> Void) -> Void = pdfDocumentOpenerForTesting ?? { target, cb in
                        NSDocumentController.shared.openDocument(withContentsOf: target, display: true) { _, _, err in
                            cb(err)
                        }
                    }
                    openBlock(resolvedURL) { error in
                        DispatchQueue.main.async {
                            if let error {
                                DocumentOpenSupport.captureOpenFailureAsync(error, for: resolvedURL) { incident in
                                    let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: resolvedURL) {
                                        NSDocumentController.shared.openDocument(nil)
                                    }
                                    ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                                }
                            } else {
                                RecentDocumentHistory.shared.record(resolvedURL, replacing: resolvedURL != url ? url : nil)
                            }
                        }
                    }
                }
            }
        }

        /// Owns terminal PDF failure delivery independently of coordinator lifetime or document switches
        /// so delayed PDF failures never disappear on close or retry the wrong document B (H9-11).
        internal static func deliverTerminalPDFOutcome(
            succeeded: Bool,
            destinationName: String,
            expectedFileURL: URL?,
            exportScope: UUID,
            frozenSettings: [String: Any],
            frozenUILanguage: String? = nil,
            attemptSequence: UInt64,
            coordinator: Coordinator?,
            captureAttemptID: UUID? = nil,
            stage: String = "print-pdf",
            preservedConflict: (url: URL, isHidden: Bool)? = nil,
            reopenOriginalDocument: ((URL) -> Void)? = nil
        ) {
            if let coordinator, let captureAttemptID {
                coordinator.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
            }
            if succeeded {
                os_log("Exported PDF to: %{private}@", log: OSLog(subsystem: "com.markdownquicklook.app", category: "MarkdownWebView"), type: .default, destinationName)
                if let coordinator, coordinator.currentFileURL == expectedFileURL {
                    coordinator.retireExportNotices(kind: .exportPDF, upToAttempt: attemptSequence)
                }
                return
            }
            os_log("exportPDF: NSPrintOperation failed", log: OSLog(subsystem: "com.markdownquicklook.app", category: "MarkdownWebView"), type: .error)
            let resolvedFrozenLanguage = frozenUILanguage ?? (frozenSettings["uiLanguage"] as? String)
            let incident = ErrorFeedback.capture(
                .exportPDF,
                scope: exportScope,
                stage: stage,
                useCachedPreferences: true,
                frozenUILanguage: resolvedFrozenLanguage,
                frozenSettings: frozenSettings
            )
            if let conflict = preservedConflict {
                // R43 Host F-07, F-08 & R44 Host F-07: Use non-blocking async preserved-file
                // recovery tracked independently of document notices so URL changes, teardown, or
                // notice eviction transfer unresolved displaced files to detached recovery.
                let conflictID = UUID()
                let preservedURL = conflict.url
                let isHidden = conflict.isHidden
                weak var weakWindow = coordinator?.currentWebView?.window
                weak var attachedNotice: IncidentNotice?
                let recovery = IncidentNotice.makePreservedConflictRecovery(
                    preservedURL: preservedURL,
                    isHidden: isHidden,
                    defaultFilename: "Preserved-Copy.pdf",
                    allowedFileTypes: ["pdf"],
                    destinationProvider: FeedbackPanelStyle.isRunningUnderXCTest
                        ? { Self.preservedConflictDestinationProviderForTesting?() }
                        : Self.preservedConflictDestinationProviderForTesting,
                    revealHandler: FeedbackPanelStyle.isRunningUnderXCTest
                        ? { url in
                            if let h = Self.preservedConflictRevealHandlerForTesting {
                                h(url)
                            } else {
                                IncidentNotice.revealPreservedFileHandlerForTesting?(url)
                            }
                        }
                        : Self.preservedConflictRevealHandlerForTesting,
                    hostWindow: weakWindow,
                    onOutcome: { [weak coordinator] outcome in
                        if case .success = outcome, isHidden {
                            attachedNotice?.removeFromSuperview()
                            Task { @MainActor in
                                coordinator?.resolvePendingPreservedConflict(id: conflictID)
                                Self.detachedPreservedConflicts.removeAll { $0.id == conflictID }
                            }
                        }
                    }
                )
                let record = PendingExportPreservedConflict(
                    id: conflictID,
                    kind: .exportPDF,
                    originFileURL: expectedFileURL,
                    attemptSequence: attemptSequence,
                    incident: incident,
                    preservedURL: preservedURL,
                    isHidden: isHidden,
                    guidance: recovery.guidance,
                    recoveryTitle: recovery.title,
                    recoveryAction: recovery.action,
                    secondaryRecoveryTitle: nil,
                    secondaryRecoveryAction: nil
                )
                IncidentNotice.preservedConflictObserverForTesting?(
                    preservedURL,
                    isHidden,
                    recovery.title,
                    recovery.action
                )
                if let coordinator,
                   let view = coordinator.currentWebView,
                   coordinator.currentFileURL == expectedFileURL,
                   coordinator.errorRegistry.scope == exportScope {
                    coordinator.registerPendingPreservedConflict(record)
                    let mounted = IncidentNotice.attach(
                        to: view,
                        incident: incident,
                        guidance: recovery.guidance,
                        recoveryTitle: recovery.title,
                        recovery: recovery.action,
                        dismissesOnRecovery: false,
                        onDismiss: { [weak coordinator] in
                            coordinator?.resolvePendingPreservedConflict(id: conflictID)
                        },
                        attemptSequence: attemptSequence,
                        noticeGroupKey: "\(Self.preservedConflictNoticeGroupPrefix)\(conflictID.uuidString)"
                    )
                    attachedNotice = mounted
                } else {
                    Self.detachedPreservedConflicts.append(record)
                    if let testPresenter = Self.detachedPreservedConflictPresenterForTesting {
                        testPresenter(record)
                    } else {
                        ErrorFeedback.present(
                            incident,
                            guidance: recovery.guidance,
                            recoveryTitle: recovery.title,
                            recovery: recovery.action
                        )
                    }
                }
                return
            }
            if let coordinator,
               let view = coordinator.currentWebView,
               coordinator.currentFileURL == expectedFileURL,
               coordinator.errorRegistry.scope == exportScope {
                IncidentNotice.attach(
                    to: view,
                    incident: incident,
                    recoveryTitle: "Choose Another Folder",
                    recovery: { [weak coordinator] in
                        // H9-11 & H32-05: Re-verify the active document URL at click time so retry
                        // NEVER exports a different file B, while allowing a reloaded render of the
                        // same file (with a newer incident scope) to start PDF export in one click.
                        guard let coordinator,
                              coordinator.currentFileURL == expectedFileURL else {
                            if let expectedFileURL {
                                if let reopenOriginalDocument {
                                    reopenOriginalDocument(expectedFileURL)
                                } else {
                                    Self.reopenDocumentWithGuidance(expectedFileURL)
                                }
                            }
                            return
                        }
                        coordinator.handleExportPDF()
                    },
                    attemptSequence: attemptSequence,
                    relabelsAsExportAgainOnSameFileReload: true
                )
            } else {
                // Coordinator was released or switched to another document: surface failure directly
                // and offer reopening the original document rather than exporting the new active document (H9-11).
                let recoveryTitle: String? = expectedFileURL != nil ? "Open in FluxMarkdown" : nil
                let recoveryAction: (() -> Void)? = expectedFileURL.map { url in
                    {
                        if let reopenOriginalDocument {
                            reopenOriginalDocument(url)
                        } else {
                            Self.reopenDocumentWithGuidance(url)
                        }
                    }
                }
                ErrorFeedback.present(incident, recoveryTitle: recoveryTitle, recovery: recoveryAction)
            }
        }

        private enum PDFCancelDeliveryMode {
            case inline
            case detachedLiveSwitch
            case detachedTeardown
            case detachedWebContentTermination
        }

        private func runPrintOperation(
            webView: WKWebView,
            to destinationURL: URL,
            expectedFileURL: URL?,
            exportScope: UUID,
            frozenSettings: [String: Any],
            frozenUILanguage: String? = nil,
            attemptSequence: UInt64,
            captureAttemptID: UUID,
            destinationTicket: DestinationPublicationQueue.Ticket
        ) {
            let resolvedFrozenLanguage = frozenUILanguage ?? (frozenSettings["uiLanguage"] as? String)
            let reopenOverride = pdfReopenDocumentForTesting
            let arbiter = PDFPublicationArbiter()
            let settleLock = NSLock()
            var settled = false
            var runnerCancel: ((DestinationPublicationQueue.PublicationOutcome) -> Void)?
            var printTimeoutWorkItem: DispatchWorkItem?
            final class WeakCommitNoticeBox {
                weak var notice: IncidentNotice?
            }
            let commitWarningBox = WeakCommitNoticeBox()
            let commitWaitingGroupKey = "pdf-commit-\(captureAttemptID.uuidString)"

            func claimSettlement() -> Bool {
                settleLock.lock()
                defer { settleLock.unlock() }
                guard !settled else { return false }
                settled = true
                let t = printTimeoutWorkItem
                printTimeoutWorkItem = nil
                t?.cancel()
                return true
            }

            // R43 Host F-06: Route EVERY terminal PDF outcome — normal completion, preserved
            // conflict, cancel, and timeout `alreadyCompleted(TerminalResult)` — through ONE
            // settlement path so the matching `pdf-commit-…` waiting notice is always retired
            // and preserved displaced-file metadata is never dropped on a deadline race.
            let settleOutcome: (Bool, String, PDFCancelDeliveryMode, PDFPublicationArbiter.PreservedConflict?) -> Void = { [weak self, weak webView] succeeded, stage, mode, preservedConflict in
                guard claimSettlement() else { return }
                let conflictTuple = succeeded ? nil : preservedConflict.map { (url: $0.url, isHidden: $0.isHidden) }
                let deliver: () -> Void = {
                    // Always retire THIS attempt's commit-in-progress warning on terminal settlement,
                    // even if the window subsequently renamed or switched documents (H16-11, R43 Host F-06).
                    commitWarningBox.notice?.removeFromSuperview()
                    commitWarningBox.notice = nil
                    if let view = webView ?? self?.currentWebView {
                        for n in view.subviews.compactMap({ $0 as? IncidentNotice })
                            where n.noticeGroupKey == commitWaitingGroupKey {
                            n.removeFromSuperview()
                        }
                    }
                    // Only release capture handle / WebView lifecycle if THIS attempt STILL owns
                    // capture; an already-captured attempt A settling later MUST NOT interfere with B (H15-03).
                    if let self, self.activePDFPrintCancel?.id == captureAttemptID {
                        self.activePDFPrintCancel = nil
                    }
                    switch mode {
                    case .detachedTeardown:
                        // On teardown, clear export state and retire deferred renders WITHOUT
                        // rendering into the dismantled view, then present the failure detached (H13-10).
                        if let self, self.activePDFCaptureAttemptID == captureAttemptID {
                            self.clearPDFCaptureOwnership(forAttemptID: captureAttemptID, flushDeferred: false)
                            if let deferred = self.deferredRenderAfterPDFExport {
                                self.deferredRenderAfterPDFExport = nil
                                for cb in deferred.reloadCompletions { cb(nil) }
                            }
                        }
                        Self.deliverTerminalPDFOutcome(
                            succeeded: succeeded,
                            destinationName: destinationURL.lastPathComponent,
                            expectedFileURL: expectedFileURL,
                            exportScope: exportScope,
                            frozenSettings: frozenSettings,
                            frozenUILanguage: resolvedFrozenLanguage,
                            attemptSequence: attemptSequence,
                            coordinator: nil,
                            stage: stage,
                            preservedConflict: conflictTuple,
                            reopenOriginalDocument: reopenOverride
                        )
                    case .detachedWebContentTermination:
                        // R51 Host F-02 & H23-06: Release export ownership synchronously on main
                        // and promote any PDF-deferred render into `pendingRenderRequest` (while
                        // `isWebViewLoaded == false`, never rendering into the dead WebView), then
                        // deliver the inline/detached failure so recovery can immediately Export Again
                        // without blocking the window on a modal alert.
                        if let self, self.activePDFCaptureAttemptID == captureAttemptID {
                            self.clearPDFCaptureOwnership(forAttemptID: captureAttemptID, flushDeferred: true)
                        }
                        Self.deliverTerminalPDFOutcome(
                            succeeded: succeeded,
                            destinationName: destinationURL.lastPathComponent,
                            expectedFileURL: expectedFileURL,
                            exportScope: exportScope,
                            frozenSettings: frozenSettings,
                            frozenUILanguage: resolvedFrozenLanguage,
                            attemptSequence: attemptSequence,
                            coordinator: self,
                            stage: stage,
                            preservedConflict: conflictTuple,
                            reopenOriginalDocument: reopenOverride
                        )
                    case .detachedLiveSwitch:
                        // Drain deferred renders for the new document on a still-live coordinator,
                        // while presenting the aborted original document A failure detached (H12-05).
                        self?.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                        Self.deliverTerminalPDFOutcome(
                            succeeded: succeeded,
                            destinationName: destinationURL.lastPathComponent,
                            expectedFileURL: expectedFileURL,
                            exportScope: exportScope,
                            frozenSettings: frozenSettings,
                            frozenUILanguage: resolvedFrozenLanguage,
                            attemptSequence: attemptSequence,
                            coordinator: nil,
                            stage: stage,
                            preservedConflict: conflictTuple,
                            reopenOriginalDocument: reopenOverride
                        )
                    case .inline:
                        Self.deliverTerminalPDFOutcome(
                            succeeded: succeeded,
                            destinationName: destinationURL.lastPathComponent,
                            expectedFileURL: expectedFileURL,
                            exportScope: exportScope,
                            frozenSettings: frozenSettings,
                            frozenUILanguage: resolvedFrozenLanguage,
                            attemptSequence: attemptSequence,
                            coordinator: self,
                            captureAttemptID: captureAttemptID,
                            stage: stage,
                            preservedConflict: conflictTuple,
                            reopenOriginalDocument: reopenOverride
                        )
                    }
                }
                if Thread.isMainThread {
                    deliver()
                } else {
                    DispatchQueue.main.async(execute: deliver)
                }
            }

            // Retain an attempt-scoped pre-commit cancellation handle through the print callback so
            // teardown, document switches, WebContent loss, or stalled runners cancel pre-commit work,
            // release the destination ticket, clear `isExportingPDF`, and settle cleanly (H12-05, H13-10, H14-09, H15-03, R51 Host F-02).
            let cancelPrintAttempt: (PDFCancelReason) -> Void = { [weak self] reason in
                let mode: PDFCancelDeliveryMode
                let cancelOutcome: DestinationPublicationQueue.PublicationOutcome
                switch reason {
                case .teardown:
                    mode = .detachedTeardown
                    cancelOutcome = .cancelled
                case .documentSwitch:
                    mode = .detachedLiveSwitch
                    cancelOutcome = .cancelled
                case .webContentTermination:
                    mode = .detachedWebContentTermination
                    cancelOutcome = .failed
                }
                switch arbiter.resolveExternalInterruptWithResult() {
                case .cancelledBeforeCommit:
                    settleLock.lock()
                    let cancelFn = runnerCancel
                    runnerCancel = nil
                    settleLock.unlock()
                    cancelFn?(cancelOutcome)
                    DestinationPublicationQueue.shared.cancelTicket(destinationTicket, outcome: cancelOutcome)
                    settleOutcome(false, "print-pdf", mode, nil)
                case .alreadyCompleted(let result):
                    settleOutcome(result.succeeded, "print-pdf", mode, result.preservedConflict)
                case .commitInProgress:
                    // Print capture is already immutable; release THIS attempt's WebView capture
                    // ownership so switching documents or WebContent loss never freezes behind slow
                    // destination I/O (H14-09, H15-03, R51 Host F-02).
                    let flushDeferred = (reason != .teardown)
                    let clearNow: () -> Void = {
                        self?.clearPDFCaptureOwnership(forAttemptID: captureAttemptID, flushDeferred: flushDeferred)
                    }
                    if Thread.isMainThread {
                        clearNow()
                    } else {
                        DispatchQueue.main.async(execute: clearNow)
                    }
                case .alreadyCancelled:
                    break
                }
            }
            activePDFPrintCancel = (id: captureAttemptID, cancel: cancelPrintAttempt)

            // Host deadline covering preflight + NSPrintOperation so a stalled runner never wedges
            // `isExportingPDF` or leaks an outstanding destination ticket (H12-05, H14-09, H15-03, H15-12, H16-10, H16-11).
            let timeoutSeconds = pdfPrintTimeoutForTesting ?? 60.0
            let timeoutItem = DispatchWorkItem { [weak self, weak webView] in
                switch arbiter.resolveExternalInterruptWithResult() {
                case .cancelledBeforeCommit:
                    settleLock.lock()
                    let cancelFn = runnerCancel
                    runnerCancel = nil
                    settleLock.unlock()
                    // Pass `.failed` into runner cleanup so the FIRST ticket release records a real
                    // failure for quit accounting instead of `.cancelled` (H16-10).
                    cancelFn?(.failed)
                    DestinationPublicationQueue.shared.cancelTicket(destinationTicket, outcome: .failed)
                    settleOutcome(false, "export-timeout", .inline, nil)
                case .alreadyCompleted(let result):
                    settleOutcome(result.succeeded, "print-pdf", .inline, result.preservedConflict)
                case .commitInProgress:
                    // Destination commit itself stalled past the deadline: release THIS attempt's WebView
                    // ownership, recheck settlement + document + view + scope using the frozen export
                    // context, and fall back to detached recovery if the window moved on (H14-09, H15-03, H16-11).
                    DispatchQueue.main.async {
                        settleLock.lock()
                        let alreadySettled = settled
                        settleLock.unlock()
                        guard !alreadySettled else { return }
                        self?.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                        let guidance = "The PDF export is still waiting on the destination folder. Check whether the file was saved before trying again or choosing another folder."
                        let incident = ErrorFeedback.capture(
                            .exportPDF,
                            scope: exportScope,
                            stage: "commit-pdf",
                            useCachedPreferences: true,
                            frozenUILanguage: resolvedFrozenLanguage,
                            frozenSettings: frozenSettings
                        )
                        if let self,
                           let originatingWebView = webView,
                           self.currentWebView === originatingWebView,
                           self.currentFileURL == expectedFileURL,
                           self.errorRegistry.scope == exportScope {
                            let attached = IncidentNotice.attach(
                                to: originatingWebView,
                                incident: incident,
                                guidance: guidance,
                                recoveryTitle: "Choose Another Folder",
                                recovery: { [weak self] in
                                    guard let self,
                                          self.currentFileURL == expectedFileURL else {
                                        if let expectedFileURL {
                                            if let reopenOverride {
                                                reopenOverride(expectedFileURL)
                                            } else {
                                                Self.reopenDocumentWithGuidance(expectedFileURL)
                                            }
                                        }
                                        return
                                    }
                                    self.handleExportPDF()
                                },
                                attemptSequence: attemptSequence,
                                noticeGroupKey: commitWaitingGroupKey
                            )
                            commitWarningBox.notice = attached
                        } else {
                            let recoveryTitle: String? = expectedFileURL != nil ? "Open in FluxMarkdown" : nil
                            let recoveryAction: (() -> Void)? = expectedFileURL.map { url in
                                {
                                    if let reopenOverride {
                                        reopenOverride(url)
                                    } else {
                                        Self.reopenDocumentWithGuidance(url)
                                    }
                                }
                            }
                            ErrorFeedback.present(
                                incident,
                                guidance: guidance,
                                recoveryTitle: recoveryTitle,
                                recovery: recoveryAction
                            )
                        }
                    }
                case .alreadyCancelled:
                    break
                }
            }
            settleLock.lock()
            printTimeoutWorkItem = timeoutItem
            settleLock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeoutSeconds), execute: timeoutItem)

            let releaseCaptureOwnership: () -> Void = { [weak self] in
                self?.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
            }
            if let testRunnerWithHook = pdfPrintOperationRunnerWithCaptureHookForTesting {
                testRunnerWithHook(destinationURL, destinationTicket, {
                    _ = arbiter.tryBeginCommit()
                    releaseCaptureOwnership()
                }) { success in
                    let conflict = success ? nil : arbiter.completedPreservedConflict
                    _ = arbiter.finishCommit(succeeded: success, preservedConflict: conflict)
                    DestinationPublicationQueue.shared.cancelTicket(destinationTicket, outcome: success ? .succeeded : .failed)
                    settleOutcome(success, "print-pdf", .inline, conflict)
                }
                return
            }
            if let testRunner = pdfPrintOperationRunnerForTesting {
                testRunner(destinationURL, destinationTicket) { success in
                    DestinationPublicationQueue.shared.cancelTicket(destinationTicket, outcome: success ? .succeeded : .failed)
                    settleOutcome(success, "print-pdf", .inline, nil)
                }
                return
            }
            guard let window = webView.window else {
                if arbiter.tryCancelBeforeCommit() {
                    DestinationPublicationQueue.shared.cancelTicket(destinationTicket, outcome: .failed)
                    guard claimSettlement() else { return }
                    finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                    os_log("exportPDF: webView has no window when starting print operation", log: logger, type: .error)
                    showFailure(.exportPDF, recoveryTitle: "Choose Another Folder", recovery: { [weak self] in self?.handleExportPDF() }, attemptSequence: attemptSequence, relabelsAsExportAgainOnSameFileReload: true)
                }
                return
            }

            let protectedURLs = expectedFileURL.map { [$0] } ?? []
            var preservedConflict: PDFPublicationArbiter.PreservedConflict? = nil
            // Resolve protected input identity off the main thread inside WebRendererHost.exportPDF (H8-06, H11-03, H12-05, H14-09, H16-10, H28-04, R41 F-05, R43 Host F-06).
            _ = WebRendererHost.exportPDF(
                from: webView,
                in: window,
                to: destinationURL,
                protectedInputURLs: protectedURLs,
                protectedInputIdentity: nil,
                arbiter: arbiter,
                destinationTicket: destinationTicket,
                replaceConfirmationProvider: pdfReplaceConfirmationProviderForTesting,
                onRunnerCreatedWithOutcome: { cancelFn in
                    settleLock.lock()
                    let alreadySettled = settled
                    if !alreadySettled {
                        runnerCancel = cancelFn
                    }
                    settleLock.unlock()
                    if alreadySettled {
                        cancelFn(.failed)
                    }
                },
                onPrintCaptureCompleted: {
                    // Release WebView rendering & capture ownership for THIS attempt ONLY once
                    // NSPrintOperation capture is immutable (H14-09, H15-03).
                    releaseCaptureOwnership()
                },
                onPreservedConflict: { url, isHidden in
                    preservedConflict = PDFPublicationArbiter.PreservedConflict(url: url, isHidden: isHidden)
                },
                onCancelled: { [weak self] in
                    guard claimSettlement() else { return }
                    settleLock.lock()
                    let timeoutWork = printTimeoutWorkItem
                    printTimeoutWorkItem = nil
                    settleLock.unlock()
                    timeoutWork?.cancel()
                    commitWarningBox.notice?.removeFromSuperview()
                    commitWarningBox.notice = nil
                    self?.finishPDFExportLifecycle(forAttemptID: captureAttemptID)
                }
            ) { success in
                let conflict = success ? nil : (preservedConflict ?? arbiter.completedPreservedConflict)
                settleOutcome(success, "print-pdf", .inline, conflict)
            }
        }

        internal func startFileMonitoringForTesting() {
            startFileMonitoring()
        }

        private func startFileMonitoring() {
            stopFileMonitoring()
            guard let url = currentFileURL else { return }

            hostFileMonitor.start(
                url: url,
                pollingInterval: pollingIntervalForTesting ?? pollingInterval,
                isStillActive: { [weak self] in
                    guard let self else { return false }
                    return self.currentFileURL == url && self.currentWebView != nil
                },
                onInitialRevision: { [weak self] initialRev in
                    guard let self, self.currentFileURL == url else { return }
                    // Keep observed disk revision separate from displayed `lastKnownFileRevision` so an external
                    // write occurring between FileWrapper load and initial stat is never skipped (H13).
                    self.lastObservedDiskRevision = initialRev
                    if self.lastKnownFileRevision == nil {
                        self.reloadFromDisk(url: url, isReconciliation: true)
                    }
                    os_log("🟢 File monitoring started: %{private}@", log: self.logger, type: .default, url.lastPathComponent)
                },
                onPollRevision: { [weak self] rev in
                    guard let self, self.currentFileURL == url else { return }
                    self.lastObservedDiskRevision = rev
                    // Stop re-reading and re-alerting the exact same descriptor-pinned unreadable revision every 2 seconds.
                    if let failedRev = self.lastFailedFileRevision, failedRev == rev {
                        return
                    }
                    let hasPendingPreFstatAccessFailure = (self.accessFailureTracker.activeFailure != nil)
                    let missingBaselineRevision = (self.lastKnownFileRevision == nil)
                    let changed: Bool
                    if hasPendingPreFstatAccessFailure || missingBaselineRevision {
                        // Allow silent poll retries after a pre-fstat open denial (H16), and when
                        // no displayed baseline revision has been reconciled for this URL yet (e.g.
                        // after startup fell back to polling on a document switch — R46 F-08),
                        // ALWAYS reconcile from disk instead of comparing stale size/mtime fields.
                        changed = true
                    } else if let knownRev = self.lastKnownFileRevision {
                        changed = rev != knownRev
                    } else {
                        changed = FileMonitorHelpers.shouldReload(
                            newSize: rev.size, newMtime: rev.modificationDate,
                            knownSize: self.lastKnownFileSize, knownMtime: self.lastKnownFileModificationDate
                        )
                    }
                    guard changed else { return }
                    os_log("🟢 [poll] File changed, re-rendering: %{private}@", log: self.logger, type: .default, url.lastPathComponent)
                    self.reloadFromDisk(url: url, isReconciliation: missingBaselineRevision)
                },
                onWriteEvent: { [weak self] in
                    self?.handleFileChange()
                },
                onRenameOrDelete: { [weak self] in
                    guard let self, self.currentFileURL == url, self.currentWebView != nil else { return }
                    os_log("🟡 File replaced/renamed — restarting monitor: %{private}@",
                           log: self.logger, type: .debug, url.lastPathComponent)
                    self.startFileMonitoring()
                    self.reloadFromDisk(url: url, isUnverifiedWrite: true)
                },
                onPollUnavailable: { [weak self] in
                    guard let self, self.currentFileURL == url, self.currentWebView != nil else { return }
                    // H33-11: Reconcile unavailable/timed-out file-monitor polls through the
                    // deduplicated generation-checked reload path so lost directory permissions or
                    // stalled storage surface an actionable reload recovery notice instead of
                    // silently keeping a stale preview.
                    self.reloadFromDisk(url: url, isReconciliation: true)
                }
            )
        }

        private func stopFileMonitoring() {
            hostFileMonitor.stop()
            activeDiskReadTimeoutWorkItem?.cancel()
            activeDiskReadTimeoutWorkItem = nil
            fileReadVersion.next()
            activeReadToken = nil
            pendingReloadWhileReading = false
            pendingUnverifiedWriteWhileReading = false
        }

        internal func triggerReloadFromDiskForTesting(url: URL, force: Bool = true, isReconciliation: Bool = false, completion: ((Bool?) -> Void)? = nil) {
            reloadFromDisk(url: url, force: force, isReconciliation: isReconciliation, completion: completion)
        }

        private func reloadFromDisk(url: URL, force: Bool = false, isReconciliation: Bool = false, isUnverifiedWrite: Bool = false, internalRetryCount: Int = 0, completion: ((Bool?) -> Void)? = nil) {
            if isFileReadInFlight && !force && internalRetryCount == 0 {
                // Record dirty event; distinguish unverified file-watch write events from polled revisions (H5-03).
                pendingReloadWhileReading = true
                if isUnverifiedWrite {
                    pendingUnverifiedWriteWhileReading = true
                }
                return
            }
            let readLimiter = diskReadWorkerLimiter
            guard readLimiter.tryAcquire() else {
                pendingDeferredPDFExportRequest = nil
                if force {
                    showFailure(
                        .reload,
                        guidance: "Previous file reads are still waiting on storage. Choose another file or wait for storage to respond, then try again.",
                        error: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)),
                        reason: .operationFailed,
                        stage: "timeout",
                        recoveryTitle: "Choose Another File",
                        recovery: { [weak self] in
                            if let hook = self?.openAnotherDocumentForTesting {
                                hook()
                            } else {
                                NSDocumentController.shared.openDocument(nil)
                            }
                        }
                    )
                    completion?(false)
                } else {
                    completion?(nil)
                }
                return
            }
            if force {
                lastFailedFileRevision = nil
                accessFailureTracker.reset()
            }
            activeDiskReadTimeoutWorkItem?.cancel()
            activeDiskReadTimeoutWorkItem = nil
            exportInvalidationVersion.next()
            requestedReadGeneration += 1
            let capturedReadGen = requestedReadGeneration
            let generation = fileReadVersion.next()
            activeReadToken = generation
            pendingReloadWhileReading = false
            pendingUnverifiedWriteWhileReading = false
            let customTSVReader = tsvReaderForTesting
            let customFileReader = fileReadProviderForTesting

            let settleLock = NSLock()
            var readSettled = false
            func settleCompletionOnce(_ value: Bool?) {
                settleLock.lock()
                let shouldInvoke = !readSettled
                readSettled = true
                settleLock.unlock()
                if shouldInvoke {
                    completion?(value)
                }
            }

            // Arm a generation-bound deadline BEFORE native disk I/O so an unresponsive mount
            // cannot hold `activeReadToken` open or block reloads/exports indefinitely (H18-13).
            let diskDeadline = diskReadTimeoutForTesting ?? renderTimeoutForTesting ?? 25.0
            let readTimeoutWork = DispatchWorkItem { [weak self] in
                guard let self else {
                    settleCompletionOnce(nil)
                    return
                }
                guard self.activeReadToken == generation,
                      self.fileReadVersion.isCurrent(generation),
                      self.currentFileURL == url else {
                    settleCompletionOnce(nil)
                    return
                }
                self.activeDiskReadTimeoutWorkItem = nil
                self.activeReadToken = nil
                _ = self.fileReadVersion.next()
                self.pendingReloadWhileReading = false
                self.pendingUnverifiedWriteWhileReading = false
                self.pendingDeferredPDFExportRequest = nil
                self.showFailure(
                    .reload,
                    error: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)),
                    reason: .operationFailed,
                    stage: "timeout",
                    recoveryTitle: "Try Again",
                    recovery: { [weak self] in self?.reloadFromDisk(url: url, force: true) }
                )
                settleCompletionOnce(false)
            }
            activeDiskReadTimeoutWorkItem = readTimeoutWork
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, diskDeadline), execute: readTimeoutWork)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { readLimiter.release() }
                var capturedReadRevision: BoundedFileReader.FileRevisionSnapshot? = nil
                let result = Result { () -> (String, BoundedFileReader.FileRevisionSnapshot?, Bool, Bool, Data?) in
                    if let customFileReader {
                        let out = try customFileReader(url)
                        capturedReadRevision = out.1
                        return out
                    }
                    if url.pathExtension.lowercased() == "tsv" {
                        // Use PreviewFileReader.readWithRevision directly so a disappearing or replaced
                        // TSV path preserves `changedDuringRead == true` instead of publishing stale bytes (H11-09).
                        let onOpened: (PreviewFileRevision) -> Void = { openedRev in
                            capturedReadRevision = openedRev.fileRevisionSnapshot
                        }
                        let tsvResult: (snapshot: PreviewFileReader.Snapshot, fileRevision: BoundedFileReader.FileRevisionSnapshot, changedDuringRead: Bool)
                        if let customTSVReader {
                            tsvResult = try customTSVReader(url, onOpened)
                        } else {
                            tsvResult = try PreviewFileReader.readWithRevision(url, onRevisionOpened: onOpened)
                        }
                        let resolvedRev = tsvResult.snapshot.revision.fileRevisionSnapshot
                        capturedReadRevision = resolvedRev
                        return (tsvResult.snapshot.content, resolvedRev, tsvResult.snapshot.isTruncated, tsvResult.changedDuringRead, tsvResult.snapshot.rawData)
                    }
                    do {
                        let readResult = try BoundedFileReader.readWithRevision(url, maxBytes: BoundedFileReader.documentLimit)
                        // Bind revision BEFORE decoding so a decode error pins the revision actually read, not a newer save.
                        capturedReadRevision = readResult.revision
                        let decoded = try DocumentTextDecoder.decode(readResult.data)
                        let preservedOriginalData: Data? = (decoded.encoding != .utf8 || decoded.hasBOM) ? readResult.data : nil
                        return (decoded.text, readResult.revision, false, readResult.changedDuringRead, preservedOriginalData)
                    } catch let revError as BoundedFileReader.ReadWithRevisionError {
                        // Preserve descriptor revision on oversized/read failure so dismissed reload notices stay dismissed for the same revision.
                        capturedReadRevision = revError.capturedRevision
                        throw revError.underlying
                    }
                }
                let postFailureRevision: BoundedFileReader.FileRevisionSnapshot? = {
                    if case .failure = result { return BoundedFileReader.revision(at: url) }
                    return nil
                }()
                DispatchQueue.main.async {
                    readTimeoutWork.cancel()
                    guard let self else { settleCompletionOnce(nil); return }
                    if self.activeDiskReadTimeoutWorkItem === readTimeoutWork {
                        self.activeDiskReadTimeoutWorkItem = nil
                    }
                    if self.activeReadToken == generation { self.activeReadToken = nil }
                    guard self.fileReadVersion.isCurrent(generation), self.currentFileURL == url else {
                        settleCompletionOnce(nil)
                        return
                    }
                    do {
                        let (newContent, rev, truncated, changedDuringRead, preservedOriginalData) = try result.get()
                        let recoveredFromAccessFailure = (self.accessFailureTracker.activeFailure != nil)
                        self.lastFailedFileRevision = nil
                        self.accessFailureTracker.reset()
                        switch HostReloadPolicy.afterSuccessfulRead(
                            readRevision: rev,
                            changedDuringRead: changedDuringRead,
                            pendingReloadWhileReading: self.pendingReloadWhileReading,
                            lastObservedDiskRevision: self.lastObservedDiskRevision,
                            internalRetryCount: internalRetryCount,
                            unverifiedWritePending: self.pendingUnverifiedWriteWhileReading
                        ) {
                        case .retry(let nextAttempt):
                            self.pendingReloadWhileReading = false
                            self.pendingUnverifiedWriteWhileReading = false
                            self.reloadFromDisk(url: url, force: false, isReconciliation: isReconciliation, internalRetryCount: nextAttempt, completion: { settleCompletionOnce($0) })
                            return
                        case .failBudgetExhausted:
                            self.pendingReloadWhileReading = false
                            self.pendingUnverifiedWriteWhileReading = false
                            self.pendingDeferredPDFExportRequest = nil
                            self.showFailure(.reload, recoveryTitle: "Try Again", recovery: { [weak self] in self?.reloadFromDisk(url: url, force: true) })
                            settleCompletionOnce(false)
                            return
                        case .commit:
                            break
                        }
                        self.pendingReloadWhileReading = false
                        self.pendingUnverifiedWriteWhileReading = false
                        let previousKnownRev = self.lastKnownFileRevision
                        let diskIdentityChanged: Bool
                        if let rev {
                            diskIdentityChanged = (previousKnownRev != nil && rev.identity != previousKnownRev!.identity)
                            self.lastKnownFileRevision = rev
                            self.lastObservedDiskRevision = rev
                            self.lastKnownFileSize = rev.size
                            self.lastKnownFileModificationDate = rev.modificationDate
                            self.hostFileMonitor.updateKnownRevision(rev)
                            // H-15, H-10 & R41 F-09: Invalidate ONLY the cached lookup path (`currentCanonicalFilePath`)
                            // and prior identity waiters on a real disk revision change; retain
                            // `committedDOMCanonicalPath` until the replacement DOM actually commits so
                            // scroll/save events from the live prior DOM never see nil and never trigger
                            // synchronous main-thread path resolution!
                            if let prevRev = previousKnownRev, rev != prevRev {
                                self.currentCanonicalFilePath = nil
                                self.canonicalLookupGeneration &+= 1
                                self.documentURLIdentityGeneration &+= 1
                                self.clearAllCanonicalLookupWaiters()
                            }
                        } else {
                            diskIdentityChanged = false
                        }
                        // Capture the truncation flag already displayed or in-flight BEFORE overwriting
                        // `diskIsTruncated` so a TSV growing past 500 KiB with an identical prefix never
                        // skips refreshing the truncation warning (H10-04).
                        let displayedOrInFlightTruncated = self.lastRenderedTruncated
                        // Always publish the validated document revision (including encoding-only / BOM-only
                        // changes and deliberately absent `originalData == nil`) BEFORE the no-rerender
                        // reconciliation shortcut so Save/Duplicate never serialize stale bytes (H8-04, H9-04).
                        self.diskIsTruncated = truncated
                        self.onDiskReload?(newContent, truncated, preservedOriginalData)
                        // If a startup reconciliation read confirms disk bytes already match the displayed/pending content
                        // byte-for-byte (preserving NFC vs NFD distinctions, H6-25) AND file identity did not change (H-15),
                        // record the verified revision without forcing a redundant full re-render (H13).
                        let matchesLastRendered = self.lastRenderedContent.utf8.elementsEqual(newContent.utf8)
                        let matchesPending = self.pendingRenderRequest.map { $0.content.utf8.elementsEqual(newContent.utf8) } ?? false
                        let alreadyDisplayedWithSameTruncation = (matchesLastRendered && self.pendingRenderRequest == nil && displayedOrInFlightTruncated == truncated)
                        if isReconciliation && !recoveredFromAccessFailure && !diskIdentityChanged && (alreadyDisplayedWithSameTruncation || matchesPending) {
                            if let webView = self.currentWebView {
                                for n in webView.subviews.compactMap({ $0 as? IncidentNotice })
                                    where !n.isFallbackOverlay && n.failureKind == .reload {
                                    n.removeFromSuperview()
                                }
                            }
                            // H-10 & R41 F-09: If `currentCanonicalFilePath` is nil (e.g. a slow
                            // TSV lookup exceeded grace or a same-bytes revision cleared the lookup
                            // cache) and no lookup is in flight for this identity generation, start
                            // one fresh late-bind lookup!
                            let activeIdentityGen = self.documentURLIdentityGeneration
                            if self.currentCanonicalFilePath == nil,
                               self.isDOMMountedForCurrentURL,
                               !self.hasInFlightCanonicalLookup(for: url, identityGeneration: activeIdentityGen) {
                                let resolver = self.canonicalPathResolverForTesting ?? { ReadingJourneyStore.path($0) }
                                let lateSlotKey = "late-bind:\(activeIdentityGen)"
                                _ = self.requestCoalescedCanonicalPathLookup(
                                    for: url,
                                    identityGeneration: activeIdentityGen,
                                    slotKey: lateSlotKey,
                                    resolver: resolver
                                ) { [weak self] resolved in
                                    Task { @MainActor [weak self] in
                                        guard let self,
                                              self.currentFileURL == url,
                                              self.documentURLIdentityGeneration == activeIdentityGen else { return }
                                        if self.currentCanonicalFilePath == nil {
                                            self.currentCanonicalFilePath = resolved
                                        }
                                        if let liveWebView = self.currentWebView,
                                           self.committedDOMFileURL == url,
                                           self.committedDOMCanonicalPath != resolved,
                                           self.isDOMMountedForCurrentURL {
                                            self.bindResolvedCanonicalPathToCurrentRender(resolved, for: url, in: liveWebView)
                                        }
                                    }
                                }
                            }
                            settleCompletionOnce(true)
                            self.resumeDeferredPDFExportIfReady()
                            return
                        }
                        self.contentState.receivedDiskText(newContent, for: url)
                        guard let webView = self.currentWebView else {
                            self.pendingDeferredPDFExportRequest = nil
                            settleCompletionOnce(false)
                            return
                        }
                        // Preserve the latest requested presentation (e.g. Source mode queued before handshake
                        // or during PDF export) rather than reverting to `lastViewMode`.
                        let request = PendingRenderRequest(
                            webView: webView,
                            content: newContent,
                            fileURL: url,
                            viewMode: self.requestedViewMode,
                            appearanceMode: self.requestedAppearanceMode,
                            baseFontSize: self.requestedBaseFontSize,
                            enableMermaid: self.requestedEnableMermaid,
                            enableKatex: self.requestedEnableKatex,
                            enableEmoji: self.requestedEnableEmoji,
                            enableTypst: self.requestedEnableTypst,
                            codeHighlightTheme: self.requestedCodeHighlightTheme,
                            collapseBlockquotesByDefault: self.requestedCollapseBlockquotesByDefault,
                            showLineNumbers: self.requestedShowLineNumbers,
                            showCopyButtons: self.requestedShowCopyButtons,
                            nativeToolbarWidth: self.requestedNativeToolbarWidth,
                            forceFullRender: RenderExecutionPolicy.diskReloadForcesFullRender,
                            isDiskReload: true,
                            readGeneration: capturedReadGen,
                            reloadCompletions: completion != nil ? [{ settleCompletionOnce($0) }] : []
                        )
                        self.enqueuePendingRender(request)
                        if self.isWebViewLoaded {
                            self.flushPendingRender()
                        }
                    } catch {
                        let nsError = error as NSError
                        let decision = HostReloadPolicy.afterFailedRead(
                            capturedReadRevision: capturedReadRevision,
                            postFailureRevision: postFailureRevision,
                            pendingReloadWhileReading: self.pendingReloadWhileReading,
                            internalRetryCount: internalRetryCount
                        )
                        self.lastFailedFileRevision = decision.pinnedFailedRevision
                        self.pendingReloadWhileReading = false
                        if decision.shouldRetry {
                            self.reloadFromDisk(url: url, force: false, isReconciliation: isReconciliation, internalRetryCount: decision.nextAttempt, completion: { settleCompletionOnce($0) })
                            return
                        }
                        self.pendingDeferredPDFExportRequest = nil
                        os_log("Reload failed (domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                        // Deduplicate repeated pre-fstat access failures (`capturedReadRevision == nil`) so 2s polling
                        // does not replace or re-mount a dismissed notice while still allowing permission recovery (H16).
                        if capturedReadRevision == nil {
                            let check = self.accessFailureTracker.shouldPresentNotice(
                                path: url.path,
                                error: error,
                                statRevision: postFailureRevision,
                                force: force
                            )
                            if check.shouldPresent {
                                let fp = check.fingerprint
                                self.showFailure(.reload, error: error, recoveryTitle: "Try Again", recovery: { [weak self] in
                                    self?.reloadFromDisk(url: url, force: true)
                                }, onDismiss: { [weak self] in
                                    self?.accessFailureTracker.markDismissed(for: fp)
                                })
                            }
                        } else {
                            self.showFailure(.reload, error: error, recoveryTitle: "Try Again", recovery: { [weak self] in self?.reloadFromDisk(url: url, force: true) })
                        }
                        settleCompletionOnce(false)
                    }
                }
            }
        }

        private func handleFileChange() {
            guard let url = currentFileURL else { return }
            reloadFromDisk(url: url, isUnverifiedWrite: true)
        }

        private func showDestinationFailure(_ text: String, error: Error? = nil) {
            guard let view = currentWebView else { return }
            let incident = errorRegistry.nativeFailure(.link, error: error)
            IncidentNotice.attachCopyLinkFailure(to: view, incident: incident, text: text)
        }

        private func showDestinationFailure(_ url: URL, error: Error? = nil) {
            showDestinationFailure(LinkNavigation.clipboardText(for: url), error: error)
        }

        /// Test-injectable external URL opener so link-routing tests never launch a real browser (Q16-09).
        internal var externalURLOpenerForTesting: ((URL) -> Bool)?
        /// Test-injectable local Markdown document opener so link-rebinding tests verify exact open calls without launching windows (H17-35).
        internal var documentOpenerForTesting: ((URL, @escaping (Error?) -> Void) -> Void)?

        internal func handleLinkClickForTesting(href: String) {
            handleLinkClick(href: href)
        }

        private func handleLinkClick(href: String) {
            if href == GitHubStar.repository.absoluteString {
                GitHubStar.showRepository()
                return
            }

            // Reject clicks arriving during an A -> B rebind gap before B's DOM actually commits
            // so a relative link still visible in A can never resolve against B's directory (H13-05).
            guard isDOMMountedForCurrentURL, committedDOMFileURL == currentFileURL else {
                os_log("Ignoring link click during document transition before new DOM commits", log: logger, type: .debug)
                return
            }

            let expectedScope = errorRegistry.scope
            let expectedOrigin = committedDOMFileURL
            // Allocate arrival sequence AT CLICK TIME so cross-file links follow user click order
            // rather than asynchronous canonical resolution order (H24-32).
            let clickArrivalSeq = DocumentPositionStore.nextArrivalSequence()
            LinkNavigation.routeHrefAsync(href, relativeTo: expectedOrigin) { [weak self] route in
                guard let self,
                      self.errorRegistry.scope == expectedScope,
                      self.currentFileURL == expectedOrigin else { return }
                switch route {
                case .ignore:
                    return
                case .externalURL(let url):
                    os_log("🔵 Opening external URL: %{private}@", log: self.logger, type: .default, url.absoluteString)
                    let opened = (self.externalURLOpenerForTesting ?? { NSWorkspace.shared.open($0) })(url)
                    if !opened { self.showDestinationFailure(url) }
                case .unsupportedScheme(let raw):
                    os_log("🔵 Unsupported link scheme blocked", log: self.logger, type: .default)
                    self.showDestinationFailure(raw)
                case .localProbeTimedOut(let raw):
                    os_log("🔴 Local link probe timed out", log: self.logger, type: .error)
                    let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                    self.showDestinationFailure(raw, error: timeoutErr)
                case .localLink(let link):
                    guard let fileURL = expectedOrigin else { return }
                    let targetURL = link.url
                    let fragment = link.fragment
                    os_log("🔵 Opening local file: %{private}@ anchor: %{private}@ line: %{public}@",
                           log: self.logger, type: .default, targetURL.lastPathComponent, fragment ?? "(none)",
                           link.line.map(String.init) ?? "(none)")
                    switch LinkNavigation.action(for: link) {
                    case .openFluxMarkdown(let position):
                        // H34-08 & H-08: Record the latest arrival sequence for this requested
                        // target URL in BOTH Coordinator and AppDelegate BEFORE async resolution so
                        // a retargeted symlink (`current.md`: A -> B) or newer URL/link open always
                        // supersedes an earlier slow callback for the same requested path!
                        let requestedTargetPath = targetURL.standardizedFileURL.path
                        self.beginLinkClickSequence(clickArrivalSeq, for: targetURL)
                        let requestedArrivalLease = AppDelegate.beginRequestedURLArrival(clickArrivalSeq, for: requestedTargetPath)
                        var didFinishClickTrack = false
                        let finishClickTrack: () -> Void = { [weak self] in
                            guard !didFinishClickTrack else { return }
                            didFinishClickTrack = true
                            requestedArrivalLease.finish()
                            self?.endLinkClickSequence(for: targetURL)
                        }
                        // Avoid synchronous symlink resolution on the main thread: use cached origin canonical
                        // path and resolve target (and missing origin path) off-main before updating stores (H11-11).
                        let cachedOriginCanonical = self.currentCanonicalFilePath
                        DocumentOpenSupport.resolveForOpeningWithCanonicalPathAsync(targetURL) { [weak self] result in
                            guard let self,
                                  self.errorRegistry.scope == expectedScope,
                                  self.currentFileURL == fileURL else {
                                finishClickTrack()
                                return
                            }
                            switch result {
                            case .failure(let error):
                                guard self.isLinkClickCurrent(clickArrivalSeq, requestedTargetURL: targetURL) else {
                                    finishClickTrack()
                                    return
                                }
                                self.showOpenFailure(
                                    error,
                                    for: targetURL,
                                    expectedScope: expectedScope,
                                    expectedOrigin: fileURL,
                                    clickArrivalSequence: clickArrivalSeq,
                                    requestedTargetURL: targetURL,
                                    onFinished: finishClickTrack
                                )
                            case .success(let resolved):
                                let openWithOriginCanonical: (String?) -> Void = { [weak self] originCanonical in
                                    guard let self,
                                          self.errorRegistry.scope == expectedScope,
                                          self.currentFileURL == fileURL else {
                                        finishClickTrack()
                                        return
                                    }
                                    // H-08: Recheck per-click and requested-path arrival BEFORE
                                    // mutating any intent store so a stale resolution for a
                                    // retargeted symlink never opens an older destination!
                                    guard self.isLinkClickCurrent(clickArrivalSeq, requestedTargetURL: targetURL) else {
                                        finishClickTrack()
                                        return
                                    }
                                    if let originCanonical, self.currentCanonicalFilePath == nil {
                                        self.currentCanonicalFilePath = originCanonical
                                    }
                                    let originState = originCanonical.flatMap { ReadingJourneyStore.shared.state(canonicalPath: $0) } ?? .initial
                                    let targetCanonical = resolved.canonicalPath
                                    // H27-12 & H-08: Sequence local link opens through the SAME
                                    // 3-store arrival helper WITH `requestedPath` so omitted older
                                    // intents are cleared atomically and retargeted symlinks stay ordered!
                                    guard let accepted = AppDelegate.acceptDocumentOpenIntents(
                                        for: resolved.url,
                                        canonicalPath: targetCanonical,
                                        requestedPath: requestedTargetPath,
                                        arrivalSequence: clickArrivalSeq,
                                        position: position,
                                        wantsSearch: false,
                                        windowPlacement: nil
                                    ) else {
                                        // Superseded by a newer click/URL event targeting the same requested or canonical file (H24-32, H-08).
                                        finishClickTrack()
                                        return
                                    }
                                    let id = accepted.positionID
                                    var resolvedTargetWindowNumber: Int? = nil
                                    let openTarget: (URL, @escaping (Error?) -> Void) -> Void = self.documentOpenerForTesting ?? { url, done in
                                        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { document, _, error in
                                            DispatchQueue.main.async {
                                                resolvedTargetWindowNumber = document?.windowControllers.first?.window?.windowNumber
                                                done(error)
                                            }
                                        }
                                    }
                                    openTarget(resolved.url) { [weak self] error in
                                        DispatchQueue.main.async {
                                            if let error {
                                                if let id {
                                                    DocumentPositionStore.shared.discard(for: resolved.url, id: id, canonicalPath: targetCanonical)
                                                }
                                                guard let self,
                                                      self.isLinkClickCurrent(clickArrivalSeq, requestedTargetURL: targetURL, canonicalPath: targetCanonical) else {
                                                    finishClickTrack()
                                                    return
                                                }
                                                self.showOpenFailure(
                                                    error,
                                                    for: resolved.url,
                                                    expectedScope: expectedScope,
                                                    expectedOrigin: fileURL,
                                                    clickArrivalSequence: clickArrivalSeq,
                                                    requestedTargetURL: targetURL,
                                                    canonicalTargetPath: targetCanonical,
                                                    onFinished: finishClickTrack
                                                )
                                            } else {
                                                defer { finishClickTrack() }
                                                let stillCurrent = AppDelegate.isRequestedURLArrivalCurrent(clickArrivalSeq, for: requestedTargetPath)
                                                    && AppDelegate.isDocumentOpenArrivalCurrent(clickArrivalSeq, forCanonicalPath: targetCanonical)
                                                    && (self?.isLinkClickCurrent(clickArrivalSeq, requestedTargetURL: targetURL, canonicalPath: targetCanonical) ?? true)
                                                guard stillCurrent else {
                                                    if let id {
                                                        DocumentPositionStore.shared.discard(for: resolved.url, id: id, canonicalPath: targetCanonical)
                                                    }
                                                    return
                                                }
                                                if let self,
                                                   let originCanonical,
                                                   self.errorRegistry.scope == expectedScope,
                                                   self.currentFileURL == fileURL {
                                                    ReadingJourneyStore.shared.followedLink(
                                                        from: fileURL,
                                                        state: originState,
                                                        to: resolved.url,
                                                        originCanonicalPath: originCanonical,
                                                        targetCanonicalPath: targetCanonical
                                                    )
                                                }
                                                var userInfo: [AnyHashable: Any] = [
                                                    "canonicalPath": targetCanonical,
                                                    "arrivalSequence": clickArrivalSeq
                                                ]
                                                if let targetWinNum = resolvedTargetWindowNumber {
                                                    userInfo["targetWindowNumber"] = targetWinNum
                                                }
                                                NotificationCenter.default.post(
                                                    name: DocumentPositionStore.notification,
                                                    object: resolved.url,
                                                    userInfo: userInfo
                                                )
                                            }
                                        }
                                    }
                                }
                                // R43 Host F-09: Re-check live cache and otherwise reuse the
                                // coalesced canonical lookup under a bounded deadline so a stalled
                                // origin volume opens the healthy resolved target on expiry without
                                // leaking click tracking or blocking `positionResolutionIOQueue`.
                                if let liveOriginCanonical = self.currentCanonicalFilePath ?? cachedOriginCanonical {
                                    openWithOriginCanonical(liveOriginCanonical)
                                } else {
                                    let capturedOriginIdentityGen = self.documentURLIdentityGeneration
                                    let originTimeout = max(0.05, self.linkOriginCanonicalTimeoutForTesting ?? 0.75)
                                    let originResolver = self.canonicalPathResolverForTesting ?? { DocumentOpenSupport.canonicalPhysicalPath(for: $0) }
                                    var originSettled = false
                                    var originWaiterID: UUID? = nil
                                    var originTimeoutWork: DispatchWorkItem? = nil
                                    let settleOriginOnce: (String?) -> Void = { [weak self] resolvedOrigin in
                                        guard !originSettled else { return }
                                        originSettled = true
                                        originTimeoutWork?.cancel()
                                        originTimeoutWork = nil
                                        if let wid = originWaiterID {
                                            originWaiterID = nil
                                            self?.cancelCanonicalLookupWaiter(wid, for: fileURL, identityGeneration: capturedOriginIdentityGen)
                                        }
                                        openWithOriginCanonical(resolvedOrigin)
                                    }
                                    let timerWork = DispatchWorkItem {
                                        settleOriginOnce(nil)
                                    }
                                    originTimeoutWork = timerWork
                                    DispatchQueue.main.asyncAfter(deadline: .now() + originTimeout, execute: timerWork)
                                    originWaiterID = self.requestCoalescedCanonicalPathLookup(
                                        for: fileURL,
                                        identityGeneration: capturedOriginIdentityGen,
                                        onCancel: {
                                            DispatchQueue.main.async {
                                                settleOriginOnce(nil)
                                            }
                                        },
                                        resolver: originResolver
                                    ) { resolvedOrigin in
                                        DispatchQueue.main.async {
                                            settleOriginOnce(resolvedOrigin)
                                        }
                                    }
                                    if originWaiterID == nil {
                                        // Canonical lookup pool is saturated by a stalled volume:
                                        // proceed immediately with the already-resolved target!
                                        settleOriginOnce(nil)
                                    }
                                }
                            }
                        }
                    case .openExternally:
                        if !NSWorkspace.shared.open(targetURL) { self.showDestinationFailure(targetURL) }
                    }
                }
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

            let lowerScheme = url.scheme?.lowercased()
            if lowerScheme == "http" || lowerScheme == "https" || lowerScheme == "mailto" {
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

    /// Wires context-menu Reveal in Finder availability and invocation to `coordinator.currentFileURL`
    /// so both production and runtime menu tests exercise the exact same binding (H17-41).
    static func bindRevealInFinder(on webView: ResizableWKWebView, coordinator: Coordinator) {
        webView.canRevealInFinder = { [weak coordinator] in
            coordinator?.currentFileURL?.isFileURL == true
        }
        webView.revealInFinderHandler = { [weak coordinator] in
            guard let url = coordinator?.currentFileURL, url.isFileURL else { return }
            DocumentFinderReveal.revealWithFeedback(url)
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
        // Target the originating window explicitly (dropping detached views) so Find from a
        // background window's context menu never toggles search in a different window (H24-38).
        guard let sourceWindow = self.window else { return }
        NotificationCenter.default.post(name: .toggleSearch, object: sourceWindow)
    }

    @objc func triggerRevealInFinder() {
        revealInFinderHandler?()
    }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()

        guard !hasSetInitialSize else { return }
        self.window?.minSize = WindowAccessor.minimumRestorableWindowSize
        hasSetInitialSize = true

        self.readingZoom = Self.initialReadingZoom(from: resolvedAppearancePreferences)
    }
}


/// Thread-safe store for pending anchor fragments.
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
