import AppKit
import WebKit

final class DiagramExportBridge {
    let service: DiagramExportService
    var pasteboard: NSPasteboard
    private var lastRequest: UInt64 = 0
    private var latestCopyRequest: UInt64 = 0
    private var scope = ""

    init(service: DiagramExportService = DiagramExportService(), pasteboard: NSPasteboard = .general) {
        self.service = service
        self.pasteboard = pasteboard
    }

    /// Cancels all in-flight rasterizations and invalidates any pending copy/save completions.
    func cancelAll() {
        scope = ""
        lastRequest = 0
        latestCopyRequest = 0
        service.cancelAll()
    }

    static func failureRecoveryTitle(for error: Error, action: String) -> String {
        let nsError = error as NSError
        let invalid = nsError.domain == "DiagramExport" && nsError.code == 1
        if invalid { return "Reload" }
        return action == "copy" ? "Try Again" : "Choose Another Folder"
    }

    func handle(_ message: WKScriptMessage, generation: String, fileURL: URL?, quickLook: Bool, isCurrent: @escaping () -> Bool, reload: @escaping () -> Void) {
        guard RendererBridgePolicy.accepts(message),
              let request = DiagramExportRequest.decode(message.body, generation: generation),
              let webView = message.webView else { return }
        handleRequest(request, webView: webView, generation: generation, fileURL: fileURL, quickLook: quickLook, isCurrent: isCurrent, reload: reload)
    }

    func handleRequest(_ request: DiagramExportRequest, webView: WKWebView, generation: String, fileURL: URL?, quickLook: Bool, isCurrent: @escaping () -> Bool, reload: @escaping () -> Void) {
        if scope != generation {
            scope = generation
            lastRequest = 0
            latestCopyRequest = 0
        }
        guard let sequence = UInt64(request.id), sequence > lastRequest else { return }
        lastRequest = sequence
        if request.action == "copy" {
            latestCopyRequest = sequence
        }
        weak var notice: IncidentNotice?
        let reply: (String) -> Void = { [weak webView] status in
            webView?.callAsyncJavaScript(
                "window.diagramActionResult?.(id,generation,status)",
                arguments: ["id": request.id, "generation": generation, "status": status],
                in: nil,
                in: .page,
                completionHandler: nil
            )
        }
        if quickLook && request.action != "copy" {
            guard let fileURL else { reply("failed"); return }
            func openApp() {
                SearchLaunchClient.openForReading(fileURL) { [weak webView] success in
                    guard isCurrent(), self.scope == generation else { return }
                    if success {
                        reply("openApp")
                    } else if let view = webView {
                        reply("failed")
                        IncidentNotice.attach(to: view, incident: ErrorFeedback.capture(.link, scope: UUID(uuidString: generation)), recoveryTitle: "Open in FluxMarkdown", recovery: openApp)
                    }
                }
            }
            openApp()
            return
        }
        func chooseDestination() {
            guard isCurrent(), self.scope == generation else { reply("cancelled"); return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Diagram." + request.action
            panel.allowedFileTypes = [request.action]
            if let window = webView.window {
                panel.beginSheetModal(for: window) { result in
                    if result == .OK { run(panel.url) } else { reply("cancelled") }
                }
            } else if panel.runModal() == .OK {
                run(panel.url)
            } else {
                reply("cancelled")
            }
        }
        func run(_ destination: URL?) {
            guard isCurrent(), self.scope == generation else { reply("cancelled"); return }
            let initialPasteboardChangeCount = request.action == "copy" ? self.pasteboard.changeCount : nil
            service.prepareData(request) { [weak self, weak webView] result in
                guard let self else { return }
                let stillCurrent = isCurrent() && self.scope == generation
                switch result {
                case .success(let data):
                    guard stillCurrent else { reply("cancelled"); return }
                    if request.action == "copy" {
                        // Do not let an older diagram copy overwrite a newer diagram copy or external clipboard change.
                        guard self.latestCopyRequest == sequence else { reply("cancelled"); return }
                        do {
                            let wrote = try DiagramExportService.writeToPasteboard(
                                data,
                                pasteboard: self.pasteboard,
                                expectedChangeCount: initialPasteboardChangeCount
                            )
                            if wrote {
                                notice?.removeFromSuperview()
                                reply("copied")
                            } else {
                                reply("cancelled")
                            }
                        } catch {
                            presentFailure(error, in: webView)
                        }
                    } else if let destination {
                        do {
                            try DiagramExportService.write(data, to: destination)
                            notice?.removeFromSuperview()
                            reply("saved")
                        } catch {
                            presentFailure(error, in: webView)
                        }
                    } else {
                        reply("cancelled")
                    }
                case .failure(let error):
                    if (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == CocoaError.userCancelled.rawValue {
                        reply("cancelled")
                        return
                    }
                    guard stillCurrent else { reply("failed"); return }
                    presentFailure(error, in: webView)
                }
            }
        }
        func presentFailure(_ error: Error, in view: WKWebView?) {
            reply("failed")
            guard let view, isCurrent(), self.scope == generation else { return }
            let incident = ErrorFeedback.capture(.diagramExport, error: error, scope: UUID(uuidString: generation))
            let nsError = error as NSError
            let invalid = nsError.domain == "DiagramExport" && nsError.code == 1
            let title = Self.failureRecoveryTitle(for: error, action: request.action)
            IncidentNotice.attach(to: view, incident: incident, recoveryTitle: title, recovery: {
                if invalid { reload() } else if request.action == "copy" { run(nil) } else { chooseDestination() }
            })
            notice = view.subviews.compactMap { $0 as? IncidentNotice }.last
        }
        if request.action == "copy" { run(nil) } else { chooseDestination() }
    }
}
