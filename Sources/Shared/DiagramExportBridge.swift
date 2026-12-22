import AppKit
import WebKit

final class DiagramExportBridge {
    let service: DiagramExportService
    var pasteboard: NSPasteboard
    /// Optional test override for XPC open-in-app requests (defaults to `SearchLaunchClient.openForReading`).
    var openForReading: (URL, @escaping (Bool) -> Void) -> Void = SearchLaunchClient.openForReading
    /// Optional test observer capturing `(id, generation, status)` replies delivered to the renderer.
    var replyObserver: ((String, String, String) -> Void)?
    /// Injectable file writer (defaults to validated atomic `DiagramExportService.write`) executed on `fileWriteQueue` (H8-06).
    var fileWriter: (Data, URL) throws -> Void = { try DiagramExportService.write($0, to: $1) }
    private let fileWriteQueue = DispatchQueue(label: "com.xykong.Markdown.DiagramExportWriteIO", qos: .userInitiated)
    /// Optional test override bypassing NSSavePanel so off-main file writing can be tested deterministically (H8-06).
    var saveDestinationProviderForTesting: ((String) -> URL?)?
    /// Optional test hook capturing detached late-write recovery presentation after navigation/close (Q11-17).
    var detachedFailurePresenterForTesting: ((ErrorIncident, String, @escaping () -> Void) -> Void)?
    /// Monotonic counter tracking ONLY incoming JS-allocated request IDs so native retries never consume future JS IDs.
    private var lastExternalRequestID: UInt64 = 0
    /// Separate monotonic counter for local copy attempts (initial requests + native Try Again retries).
    private var nextCopyAttemptToken: UInt64 = 0
    private var latestCopyAttemptToken: UInt64 = 0
    private var scope = ""
    private var activeNotices: [WeakNoticeBox] = []
    private var pendingFileWrites: [PendingFileWrite] = []

    /// Coordinates cancellation vs committed execution between main-thread scope retirement and `fileWriteQueue` (Q9-05).
    private final class PendingFileWrite {
        private enum State { case queued, claimed, cancelled }
        private let lock = NSLock()
        private var state: State = .queued

        func tryClaimForWrite() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard state == .queued else { return false }
            state = .claimed
            return true
        }

        @discardableResult
        func tryCancelBeforeWrite() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard state == .queued else { return false }
            state = .cancelled
            return true
        }
    }

    private final class WeakNoticeBox {
        weak var notice: IncidentNotice?
        init(_ notice: IncidentNotice) { self.notice = notice }
    }

    init(service: DiagramExportService = DiagramExportService(), pasteboard: NSPasteboard = .general) {
        self.service = service
        self.pasteboard = pasteboard
    }

    /// Cancels all in-flight rasterizations, unclaimed file writes, tracked notices, and pending completions.
    func cancelAll() {
        scope = ""
        lastExternalRequestID = 0
        nextCopyAttemptToken = 0
        latestCopyAttemptToken = 0
        for pendingWrite in pendingFileWrites {
            pendingWrite.tryCancelBeforeWrite()
        }
        pendingFileWrites.removeAll()
        for box in activeNotices {
            box.notice?.removeFromSuperview()
        }
        activeNotices.removeAll()
        service.cancelAll()
    }

    /// Retires stale diagram notices and pending attempts when the rendered document scope rotates (H7-07, Q7-15).
    func retireNotices(forScopeChangedTo newScope: String) {
        guard !scope.isEmpty, scope != newScope else { return }
        cancelAll()
    }

    internal func trackNoticeForTesting(_ notice: IncidentNotice, scope testScope: String) {
        scope = testScope
        trackNotice(notice)
    }

    private func trackNotice(_ notice: IncidentNotice?) {
        activeNotices.removeAll { $0.notice == nil }
        if let notice {
            activeNotices.append(WeakNoticeBox(notice))
        }
    }

    static func failureRecoveryTitle(for error: Error, action: String) -> String {
        let nsError = error as NSError
        let invalid = nsError.domain == "DiagramExport" && nsError.code == 1
        if invalid { return "Reload" }
        return action == "copy" ? "Try Again" : "Choose Another Folder"
    }

    func handle(_ message: WKScriptMessage, generation: String, fileURL: URL?, quickLook: Bool, canOpenInHostApp: Bool = true, isCurrent: @escaping () -> Bool, reload: @escaping () -> Void) {
        guard RendererBridgePolicy.accepts(message),
              let request = DiagramExportRequest.decode(message.body, generation: generation),
              let webView = message.webView else { return }
        handleRequest(request, webView: webView, generation: generation, fileURL: fileURL, quickLook: quickLook, canOpenInHostApp: canOpenInHostApp, isCurrent: isCurrent, reload: reload)
    }

    func handleRequest(_ request: DiagramExportRequest, webView: WKWebView, generation: String, fileURL: URL?, quickLook: Bool, canOpenInHostApp: Bool = true, isCurrent: @escaping () -> Bool, reload: @escaping () -> Void) {
        if scope != generation {
            scope = generation
            lastExternalRequestID = 0
            nextCopyAttemptToken = 0
            latestCopyAttemptToken = 0
            for pendingWrite in pendingFileWrites {
                pendingWrite.tryCancelBeforeWrite()
            }
            pendingFileWrites.removeAll()
            for box in activeNotices {
                box.notice?.removeFromSuperview()
            }
            activeNotices.removeAll()
        }
        let reply: (String) -> Void = { [weak self, weak webView] status in
            self?.replyObserver?(request.id, generation, status)
            webView?.callAsyncJavaScript(
                "window.diagramActionResult?.(id,generation,status)",
                arguments: ["id": request.id, "generation": generation, "status": status],
                in: nil,
                in: .page,
                completionHandler: nil
            )
        }
        guard let initialSequence = UInt64(request.id), initialSequence > lastExternalRequestID else {
            reply("cancelled")
            return
        }
        lastExternalRequestID = initialSequence
        let initialCopyAttempt: UInt64
        if request.action == "copy" {
            nextCopyAttemptToken &+= 1
            initialCopyAttempt = nextCopyAttemptToken
            latestCopyAttemptToken = initialCopyAttempt
        } else {
            initialCopyAttempt = 0
        }
        weak var notice: IncidentNotice?
        if quickLook && request.action != "copy" {
            guard let fileURL else { reply("failed"); return }
            if !canOpenInHostApp {
                // Do not launch the host app for files above its 32 MiB limit; offer local Copy PNG instead (Q10-03).
                reply("failed")
                let localCopyRequest = DiagramExportRequest(
                    id: request.id,
                    generation: request.generation,
                    action: "copy",
                    svg: request.svg
                )
                let incident = ErrorFeedback.capture(.previewLimitBeyondApp, scope: UUID(uuidString: generation), stage: "export-diagram")
                weak var weakWebView = webView
                func copyLocalPNG() {
                    guard isCurrent(), self.scope == generation, let currentWebView = weakWebView else { return }
                    self.nextCopyAttemptToken &+= 1
                    let attempt = self.nextCopyAttemptToken
                    self.latestCopyAttemptToken = attempt
                    let initialChangeCount = self.pasteboard.changeCount
                    self.service.prepareData(localCopyRequest) { [weak self, weak currentWebView] copyResult in
                        guard let self, isCurrent(), self.scope == generation else { return }
                        switch copyResult {
                        case .success(let data):
                            guard self.latestCopyAttemptToken == attempt else { return }
                            do {
                                if try DiagramExportService.writeToPasteboard(data, pasteboard: self.pasteboard, expectedChangeCount: initialChangeCount) {
                                    notice?.removeFromSuperview()
                                    reply("copied")
                                } else {
                                    reply("cancelled")
                                }
                            } catch {
                                if let view = currentWebView {
                                    let errInc = ErrorFeedback.capture(.diagramExport, error: error, scope: UUID(uuidString: generation), stage: "export-diagram")
                                    IncidentNotice.attach(to: view, incident: errInc, recoveryTitle: "Try Again", recovery: copyLocalPNG)
                                    self.trackNotice(view.subviews.compactMap { $0 as? IncidentNotice }.last)
                                }
                            }
                        case .failure(let error):
                            guard self.latestCopyAttemptToken == attempt else { return }
                            if let view = currentWebView {
                                let nsError = error as NSError
                                let invalid = nsError.domain == "DiagramExport" && nsError.code == 1
                                let errInc = ErrorFeedback.capture(.diagramExport, error: error, scope: UUID(uuidString: generation), stage: "export-diagram")
                                IncidentNotice.attach(
                                    to: view,
                                    incident: errInc,
                                    recoveryTitle: Self.failureRecoveryTitle(for: error, action: "copy"),
                                    recovery: invalid ? reload : copyLocalPNG
                                )
                                self.trackNotice(view.subviews.compactMap { $0 as? IncidentNotice }.last)
                            }
                        }
                    }
                }
                IncidentNotice.attach(
                    to: webView,
                    incident: incident,
                    guidance: PreviewLimitNotice.revealGuidance,
                    recoveryTitle: "Copy PNG",
                    recovery: copyLocalPNG,
                    dismissesOnRecovery: false
                )
                let attached = webView.subviews.compactMap { $0 as? IncidentNotice }.last
                notice = attached
                trackNotice(attached)
                return
            }
            func openApp() {
                guard isCurrent(), self.scope == generation else { reply("cancelled"); return }
                self.openForReading(fileURL) { [weak self, weak webView] success in
                    guard let self, isCurrent(), self.scope == generation else { reply("cancelled"); return }
                    if success {
                        reply("openApp")
                    } else if let view = webView {
                        reply("failed")
                        IncidentNotice.attach(to: view, incident: ErrorFeedback.capture(.link, scope: UUID(uuidString: generation)), recoveryTitle: "Open in FluxMarkdown", recovery: openApp)
                        let attached = view.subviews.compactMap { $0 as? IncidentNotice }.last
                        notice = attached
                        self.trackNotice(attached)
                    } else {
                        reply("cancelled")
                    }
                }
            }
            openApp()
            return
        }
        func chooseDestination(attemptToken: UInt64) {
            guard isCurrent(), self.scope == generation else { reply("cancelled"); return }
            if let provider = self.saveDestinationProviderForTesting {
                if let url = provider("Diagram." + request.action) {
                    run(url, attemptToken: attemptToken)
                } else {
                    reply("cancelled")
                }
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Diagram." + request.action
            panel.allowedFileTypes = [request.action]
            if let window = webView.window {
                panel.beginSheetModal(for: window) { [weak self] result in
                    guard let self, isCurrent(), self.scope == generation else { reply("cancelled"); return }
                    if result == .OK { run(panel.url, attemptToken: attemptToken) } else { reply("cancelled") }
                }
            } else if panel.runModal() == .OK {
                guard isCurrent(), self.scope == generation else { reply("cancelled"); return }
                run(panel.url, attemptToken: attemptToken)
            } else {
                reply("cancelled")
            }
        }
        func run(_ destination: URL?, attemptToken: UInt64) {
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
                        guard self.latestCopyAttemptToken == attemptToken else { reply("cancelled"); return }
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
                            presentFailure(error, in: webView, attemptToken: attemptToken)
                        }
                    } else if let destination {
                        // Perform blocking file write + readback verification off the main thread (H8-06).
                        // Share a cancellation/claim state with `fileWriteQueue` so retired queued writes
                        // never overwrite destination, while already-claimed writes retain an operation-scoped
                        // native recovery path even after navigation or view close (Q9-05, Q11-17).
                        let writer = self.fileWriter
                        let writeQueue = self.fileWriteQueue
                        let destProvider = self.saveDestinationProviderForTesting
                        let detachedPresenter = self.detachedFailurePresenterForTesting
                        let exportAction = request.action
                        let originalScope = UUID(uuidString: generation)
                        let writeToken = PendingFileWrite()
                        self.pendingFileWrites.append(writeToken)

                        func presentDetachedWriteFailure(_ writeError: Error, preparedData: Data) {
                            let incident = ErrorFeedback.capture(.diagramExport, error: writeError, scope: originalScope, stage: "export-diagram")
                            let retryTitle = "Choose Another Folder"
                            let retryDetachedSave: () -> Void = {
                                let chosenDestination: URL?
                                if let destProvider {
                                    chosenDestination = destProvider("Diagram." + exportAction)
                                } else {
                                    let panel = NSSavePanel()
                                    panel.nameFieldStringValue = "Diagram." + exportAction
                                    panel.allowedFileTypes = [exportAction]
                                    chosenDestination = (panel.runModal() == .OK) ? panel.url : nil
                                }
                                guard let retryDestination = chosenDestination else { return }
                                writeQueue.async {
                                    let retryResult = Result { try writer(preparedData, retryDestination) }
                                    if case .failure(let retryError) = retryResult {
                                        DispatchQueue.main.async {
                                            presentDetachedWriteFailure(retryError, preparedData: preparedData)
                                        }
                                    }
                                }
                            }
                            if let detachedPresenter {
                                detachedPresenter(incident, retryTitle, retryDetachedSave)
                            } else {
                                ErrorFeedback.present(incident, recoveryTitle: retryTitle, recovery: retryDetachedSave)
                            }
                        }

                        writeQueue.async { [weak self, weak webView] in
                            guard writeToken.tryClaimForWrite() else {
                                DispatchQueue.main.async {
                                    self?.pendingFileWrites.removeAll { $0 === writeToken }
                                    reply("cancelled")
                                }
                                return
                            }
                            let writeResult = Result { try writer(data, destination) }
                            DispatchQueue.main.async {
                                self?.pendingFileWrites.removeAll { $0 === writeToken }
                                let currentAfterWrite = (self != nil) && isCurrent() && self?.scope == generation
                                switch writeResult {
                                case .success:
                                    if currentAfterWrite {
                                        notice?.removeFromSuperview()
                                    }
                                    reply("saved")
                                case .failure(let error):
                                    if let self, currentAfterWrite, let view = webView {
                                        presentFailure(error, in: view, attemptToken: attemptToken)
                                    } else {
                                        reply("failed")
                                        presentDetachedWriteFailure(error, preparedData: data)
                                    }
                                }
                            }
                        }
                    } else {
                        reply("cancelled")
                    }
                case .failure(let error):
                    if (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == CocoaError.userCancelled.rawValue {
                        reply("cancelled")
                        return
                    }
                    guard stillCurrent else { reply("cancelled"); return }
                    // Drop superseded copy failures so an older diagram never shows a dead retry after a newer copy won.
                    if request.action == "copy" && self.latestCopyAttemptToken != attemptToken {
                        reply("cancelled")
                        return
                    }
                    presentFailure(error, in: webView, attemptToken: attemptToken)
                }
            }
        }
        func presentFailure(_ error: Error, in view: WKWebView?, attemptToken: UInt64) {
            if request.action == "copy" && self.latestCopyAttemptToken != attemptToken {
                reply("cancelled")
                return
            }
            reply("failed")
            guard let view, isCurrent(), self.scope == generation else { return }
            let incident = ErrorFeedback.capture(.diagramExport, error: error, scope: UUID(uuidString: generation))
            let nsError = error as NSError
            let invalid = nsError.domain == "DiagramExport" && nsError.code == 1
            let title = Self.failureRecoveryTitle(for: error, action: request.action)
            IncidentNotice.attach(to: view, incident: incident, recoveryTitle: title, recovery: { [weak self] in
                guard let self, isCurrent(), self.scope == generation else { return }
                if invalid {
                    reload()
                } else if request.action == "copy" {
                    // Allocate a fresh local attempt token without advancing `lastExternalRequestID`
                    // so the renderer's next sequential request ID is never consumed.
                    self.nextCopyAttemptToken &+= 1
                    let retryToken = self.nextCopyAttemptToken
                    self.latestCopyAttemptToken = retryToken
                    run(nil, attemptToken: retryToken)
                } else {
                    chooseDestination(attemptToken: attemptToken)
                }
            })
            let attached = view.subviews.compactMap { $0 as? IncidentNotice }.last
            notice = attached
            self.trackNotice(attached)
        }
        if request.action == "copy" { run(nil, attemptToken: initialCopyAttempt) } else { chooseDestination(attemptToken: initialCopyAttempt) }
    }
}
