import AppKit
import WebKit

enum DiagramOpenPreflightOutcome {
    case allowHost
    case oversized
    case failed(Error)
}

final class DiagramExportBridge {
    let service: DiagramExportService
    var pasteboard: NSPasteboard
    /// Optional test override for XPC open-in-app requests (defaults to `SearchLaunchClient.openForReading`).
    private var hasCustomBoolOpenForReading = false
    var openForReading: (URL, @escaping (Bool) -> Void) -> Void = SearchLaunchClient.openForReading {
        didSet { hasCustomBoolOpenForReading = true }
    }
    /// Outcome-aware override preserving `.confirmed`, `.failed`, and `.unconfirmedTimeout` (Q16-15).
    var openForReadingWithOutcome: ((URL, @escaping (SearchLaunchOutcome) -> Void) -> Void)?

    private func performOpenForReading(_ fileURL: URL, completion: @escaping (SearchLaunchOutcome) -> Void) {
        if let outcomeOpener = openForReadingWithOutcome {
            outcomeOpener(fileURL, completion)
        } else if hasCustomBoolOpenForReading {
            openForReading(fileURL) { completion($0 ? .confirmed : .failed) }
        } else {
            SearchLaunchClient.openForReadingWithOutcome(fileURL, completion: completion)
        }
    }
    /// Optional test observer capturing `(id, generation, status)` replies delivered to the renderer.
    var replyObserver: ((String, String, String) -> Void)?
    /// Optional test observer capturing `(id, generation, status, effectiveAction)` replies delivered to the renderer (Q34-03).
    var detailedReplyObserver: ((String, String, String, String?) -> Void)?
    /// Injectable file writer override for testing; when nil, uses expectation-checked
    /// `DiagramExportService.writeWithExpectation` so external files created/changed after panel
    /// confirmation are never silently overwritten (H8-06, Q12-01, Q22-01).
    private var hasCustomFileWriter = false
    var fileWriter: (Data, URL) throws -> Void = { try DiagramExportService.write($0, to: $1) } {
        didSet { hasCustomFileWriter = true }
    }
    /// Optional hook invoked right before atomic publication inside default expectation-checked write (Q22-01).
    var beforeDestinationWriteHookForTesting: ((URL) -> Void)?
    /// Shared confirmation-ordered destination queue preventing older rasterizations from overwriting newer exports (Q12-01).
    var publicationQueue: DestinationPublicationQueue = .shared
    /// Optional test override bypassing NSSavePanel so off-main file writing can be tested deterministically (H8-06).
    var saveDestinationProviderForTesting: ((String) -> URL?)?
    /// Optional revision-bound replacement confirmation hook used when an existing leaf is first
    /// observed off-main after Save confirmation (Q27-01). When `nil` under XCTest, unconfirmed
    /// existing targets are refused without modal UI; in interactive app runs, the user is prompted.
    var replacementConfirmationProviderForTesting: ((URL, BoundedFileReader.FileRevisionSnapshot) -> Bool)?
    /// Optional test hook capturing detached late-write recovery presentation after navigation/close (Q11-17).
    var detachedFailurePresenterForTesting: ((ErrorIncident, String, @escaping () -> Void) -> Void)?
    /// Optional test hook observing preserved-conflict recovery presentations (R41 F-05).
    var preservedConflictObserverForTesting: ((URL, Bool, String, @escaping () -> Void) -> Void)?
    /// Optional test override replacing NSWorkspace reveal when recovering a preserved conflict file (R41 F-05).
    var revealPreservedFileHandlerForTesting: ((URL) -> Void)?
    /// Monotonic counter tracking ONLY incoming JS-allocated request IDs so native retries never consume future JS IDs.
    private var lastExternalRequestID: UInt64 = 0
    /// Separate monotonic counter for local copy attempts (initial requests + native Try Again retries).
    private var nextCopyAttemptToken: UInt64 = 0
    private var latestCopyAttemptToken: UInt64 = 0
    private var scope = ""
    private var activeNotices: [WeakNoticeBox] = []
    private var pendingFileWrites: [PendingFileWrite] = []

    /// Coordinates cancellation vs committed execution and destination ticket retirement across
    /// main-thread scope retirement and `DestinationPublicationQueue` (Q9-05, Q12-01).
    private final class PendingFileWrite {
        private enum State { case queued, claimed, cancelled }
        private let lock = NSLock()
        private var state: State = .queued
        private var ticket: DestinationPublicationQueue.Ticket?
        private weak var queue: DestinationPublicationQueue?

        init(ticket: DestinationPublicationQueue.Ticket? = nil, queue: DestinationPublicationQueue? = nil) {
            self.ticket = ticket
            self.queue = queue
        }

        func takeTicketForEnqueue() -> DestinationPublicationQueue.Ticket? {
            lock.lock()
            defer { lock.unlock() }
            guard state == .queued else { return nil }
            let t = ticket
            ticket = nil
            return t
        }

        func tryClaimForWrite() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard state == .queued else { return false }
            state = .claimed
            return true
        }

        @discardableResult
        func tryCancelBeforeWrite(outcome: DestinationPublicationQueue.PublicationOutcome = .cancelled) -> Bool {
            lock.lock()
            let ticketToRetire = ticket
            let queueRef = queue
            ticket = nil
            let cancelled: Bool
            if state == .queued {
                state = .cancelled
                cancelled = true
            } else {
                cancelled = false
            }
            lock.unlock()
            if let ticketToRetire {
                queueRef?.cancelTicket(ticketToRetire, outcome: outcome)
            }
            return cancelled
        }

        func retireUnusedTicket(outcome: DestinationPublicationQueue.PublicationOutcome = .cancelled) {
            lock.lock()
            let ticketToRetire = ticket
            let queueRef = queue
            ticket = nil
            lock.unlock()
            if let ticketToRetire {
                queueRef?.cancelTicket(ticketToRetire, outcome: outcome)
            }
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

    func handle(_ message: WKScriptMessage, generation: String, fileURL: URL?, quickLook: Bool, canOpenInHostApp: Bool = true, preflightOpenForReading: ((URL, @escaping (DiagramOpenPreflightOutcome) -> Void) -> Void)? = nil, noticeHostView: NSView? = nil, isCurrent: @escaping () -> Bool, reload: @escaping () -> Void) {
        guard RendererBridgePolicy.accepts(message),
              let request = DiagramExportRequest.decode(message.body, generation: generation),
              let webView = message.webView else { return }
        handleRequest(request, webView: webView, generation: generation, fileURL: fileURL, quickLook: quickLook, canOpenInHostApp: canOpenInHostApp, preflightOpenForReading: preflightOpenForReading, noticeHostView: noticeHostView, isCurrent: isCurrent, reload: reload)
    }

    func handleRequest(_ request: DiagramExportRequest, webView: WKWebView, generation: String, fileURL: URL?, quickLook: Bool, canOpenInHostApp: Bool = true, preflightOpenForReading: ((URL, @escaping (DiagramOpenPreflightOutcome) -> Void) -> Void)? = nil, noticeHostView: NSView? = nil, isCurrent: @escaping () -> Bool, reload: @escaping () -> Void) {
        let noticeContainer: NSView = noticeHostView ?? webView
        weak var weakNoticeContainer: NSView? = noticeContainer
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
        let reply: (String, String?) -> Void = { [weak self, weak webView] status, effectiveAction in
            self?.replyObserver?(request.id, generation, status)
            self?.detailedReplyObserver?(request.id, generation, status, effectiveAction)
            if let effectiveAction {
                webView?.callAsyncJavaScript(
                    "window.diagramActionResult?.(id,generation,status,effectiveAction)",
                    arguments: ["id": request.id, "generation": generation, "status": status, "effectiveAction": effectiveAction],
                    in: nil,
                    in: .page,
                    completionHandler: nil
                )
            } else {
                webView?.callAsyncJavaScript(
                    "window.diagramActionResult?.(id,generation,status)",
                    arguments: ["id": request.id, "generation": generation, "status": status],
                    in: nil,
                    in: .page,
                    completionHandler: nil
                )
            }
        }
        func emitReply(_ status: String, effectiveAction: String? = nil) {
            reply(status, effectiveAction)
        }
        guard let initialSequence = UInt64(request.id), initialSequence > lastExternalRequestID else {
            emitReply("cancelled")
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
            guard let fileURL else { emitReply("failed"); return }
            let localCopyRequest = DiagramExportRequest(
                id: request.id,
                generation: request.generation,
                action: "copy",
                svg: request.svg
            )
            weak var weakWebView = webView
            var activeFallbackCopyAttempt: UInt64?
            func copyLocalPNG() {
                guard isCurrent(), self.scope == generation, let currentWebView = weakWebView else { return }
                // Prevent overlapping duplicate activations of the same Copy PNG recovery button (Q25-04).
                if let existingAttempt = activeFallbackCopyAttempt, self.latestCopyAttemptToken == existingAttempt {
                    return
                }
                // Reactivate the original JS request ID with effectiveAction="copy" so JS advances
                // clipboard ownership (W25-07) and arms its bounded execution timeout (W25-06).
                emitReply("retrying", effectiveAction: "copy")
                self.nextCopyAttemptToken &+= 1
                let attempt = self.nextCopyAttemptToken
                self.latestCopyAttemptToken = attempt
                activeFallbackCopyAttempt = attempt
                let initialChangeCount = self.pasteboard.changeCount
                self.service.prepareData(localCopyRequest) { [weak self, weak currentWebView] copyResult in
                    if activeFallbackCopyAttempt == attempt {
                        activeFallbackCopyAttempt = nil
                    }
                    guard let self, isCurrent(), self.scope == generation else {
                        emitReply("cancelled")
                        return
                    }
                    switch copyResult {
                    case .success(let data):
                        // Always settle a superseded local Copy PNG recovery with "cancelled" so
                        // JS never keeps diagram A permanently locked in pending (Q25-04, W25-06).
                        guard self.latestCopyAttemptToken == attempt else {
                            emitReply("cancelled")
                            return
                        }
                        do {
                            if try DiagramExportService.writeToPasteboard(data, pasteboard: self.pasteboard, expectedChangeCount: initialChangeCount) {
                                notice?.removeFromSuperview()
                                emitReply("copied")
                            } else {
                                emitReply("cancelled")
                            }
                        } catch {
                            emitReply("failed")
                            if let view = weakNoticeContainer ?? currentWebView {
                                let errInc = ErrorFeedback.capture(.diagramExport, error: error, scope: UUID(uuidString: generation), stage: "export-diagram", useCachedPreferences: quickLook)
                                let attached = IncidentNotice.attach(to: view, incident: errInc, recoveryTitle: "Try Again", recovery: copyLocalPNG, attemptSequence: initialSequence, noticeGroupKey: "diagram-export")
                                notice = attached
                                self.trackNotice(attached)
                            }
                        }
                    case .failure(let error):
                        guard self.latestCopyAttemptToken == attempt else {
                            emitReply("cancelled")
                            return
                        }
                        emitReply("failed")
                        if let view = weakNoticeContainer ?? currentWebView {
                            let nsError = error as NSError
                            let invalid = nsError.domain == "DiagramExport" && nsError.code == 1
                            let errInc = ErrorFeedback.capture(.diagramExport, error: error, scope: UUID(uuidString: generation), stage: "export-diagram", useCachedPreferences: quickLook)
                            let attached = IncidentNotice.attach(
                                to: view,
                                incident: errInc,
                                recoveryTitle: Self.failureRecoveryTitle(for: error, action: "copy"),
                                recovery: invalid ? reload : copyLocalPNG,
                                attemptSequence: initialSequence,
                                noticeGroupKey: "diagram-export"
                            )
                            notice = attached
                            self.trackNotice(attached)
                        }
                    }
                }
            }
            func showOversizedCopyPNGNotice() {
                // Do not launch the host app for files above its 32 MiB limit; offer local Copy PNG instead (Q10-03, Q31-05).
                // Use cached preferences in Quick Look so a stalled home volume never blocks mounting Copy PNG (Q29-03).
                emitReply("failed")
                let view = weakNoticeContainer ?? noticeContainer
                let incident = ErrorFeedback.capture(.previewLimitBeyondApp, scope: UUID(uuidString: generation), stage: "export-diagram", useCachedPreferences: quickLook)
                let attached = IncidentNotice.attach(
                    to: view,
                    incident: incident,
                    guidance: PreviewLimitNotice.copyPNGFallbackGuidance,
                    recoveryTitle: "Copy PNG",
                    recovery: copyLocalPNG,
                    dismissesOnRecovery: false,
                    attemptSequence: initialSequence,
                    noticeGroupKey: "diagram-export"
                )
                notice = attached
                trackNotice(attached)
            }
            func openApp(alreadyAcknowledged: Bool = false) {
                guard isCurrent(), self.scope == generation else { emitReply("cancelled"); return }
                // Acknowledge ownership immediately before the 8s XPC host-launch wait so JS's 5s
                // unacknowledged transport timeout never reports false failure before success (Q25-05).
                if !alreadyAcknowledged {
                    emitReply("acknowledged", effectiveAction: "openApp")
                }
                self.performOpenForReading(fileURL) { [weak self, weak webView] outcome in
                    guard let self, isCurrent(), self.scope == generation else { emitReply("cancelled"); return }
                    switch outcome {
                    case .confirmed, .confirmedTrackingPending:
                        emitReply("openApp")
                    case .failed, .unconfirmedTimeout:
                        if let view = weakNoticeContainer ?? webView {
                            emitReply("failed")
                            let timeoutErr: Error? = outcome == .unconfirmedTimeout
                                ? NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                                : nil
                            let guidance = outcome == .unconfirmedTimeout
                                ? "FluxMarkdown did not confirm opening this document in time to save the diagram. If it did not open, you can copy this diagram as PNG instead."
                                : "Could not open this document in FluxMarkdown to save the diagram. You can copy this diagram as PNG instead."
                            let errInc = ErrorFeedback.capture(
                                .diagramExport,
                                error: timeoutErr,
                                scope: UUID(uuidString: generation),
                                stage: "export-diagram",
                                useCachedPreferences: quickLook
                            )
                            let attached = IncidentNotice.attach(
                                to: view,
                                incident: errInc,
                                guidance: guidance,
                                recoveryTitle: "Copy PNG",
                                recovery: copyLocalPNG,
                                dismissesOnRecovery: false,
                                attemptSequence: initialSequence,
                                noticeGroupKey: "diagram-export"
                            )
                            notice = attached
                            self.trackNotice(attached)
                        } else {
                            emitReply("cancelled")
                        }
                    }
                }
            }
            if let preflightOpenForReading {
                // Q31-05, Q32-03 & Q34-03: Acknowledge the size-preflight stage distinctly from the
                // subsequent host-launch stage so a 14s preflight + 7s broker launch (both within
                // their own deadlines) never collide with a single combined 20s renderer watchdog.
                emitReply("acknowledged", effectiveAction: "preflight")
                preflightOpenForReading(fileURL) { [weak self, weak webView] outcome in
                    guard let self, isCurrent(), self.scope == generation else { emitReply("cancelled"); return }
                    switch outcome {
                    case .allowHost:
                        openApp(alreadyAcknowledged: false)
                    case .oversized:
                        showOversizedCopyPNGNotice()
                    case .failed(let error):
                        if let view = weakNoticeContainer ?? webView {
                            emitReply("failed")
                            let errInc = ErrorFeedback.capture(
                                .diagramExport,
                                error: error,
                                scope: UUID(uuidString: generation),
                                stage: "preflight-size",
                                useCachedPreferences: quickLook
                            )
                            let attached = IncidentNotice.attach(
                                to: view,
                                incident: errInc,
                                guidance: "Could not open this document in FluxMarkdown to save the diagram. You can copy this diagram as PNG instead.",
                                recoveryTitle: "Copy PNG",
                                recovery: copyLocalPNG,
                                dismissesOnRecovery: false,
                                attemptSequence: initialSequence,
                                noticeGroupKey: "diagram-export"
                            )
                            notice = attached
                            self.trackNotice(attached)
                        } else {
                            emitReply("cancelled")
                        }
                    }
                }
                return
            }
            if !canOpenInHostApp {
                showOversizedCopyPNGNotice()
                return
            }
            openApp()
            return
        }
        func chooseDestination(attemptToken: UInt64, isRetry: Bool = false) {
            guard isCurrent(), self.scope == generation else { emitReply("cancelled"); return }
            guard !request.svg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                presentFailure(NSError(domain: "DiagramExport", code: 1), in: webView, attemptToken: attemptToken)
                return
            }
            // Acknowledge acceptance BEFORE presenting the interactive save sheet so the renderer's
            // 5-second transport watchdog never expires while the user chooses a destination (W24-02).
            if isRetry {
                emitReply("retrying")
            } else {
                emitReply("acknowledged")
            }
            if let provider = self.saveDestinationProviderForTesting {
                if let url = provider("Diagram." + request.action) {
                    let ticket = self.publicationQueue.reserveTicket(for: url)
                    run(url, attemptToken: attemptToken, destinationTicket: ticket)
                } else {
                    emitReply("cancelled")
                }
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Diagram." + request.action
            panel.allowedFileTypes = [request.action]
            if let window = webView.window {
                panel.beginSheetModal(for: window) { [weak self] result in
                    guard let self, isCurrent(), self.scope == generation else { emitReply("cancelled"); return }
                    if result == .OK, let url = panel.url {
                        let ticket = self.publicationQueue.reserveTicket(for: url)
                        run(url, attemptToken: attemptToken, destinationTicket: ticket)
                    } else {
                        emitReply("cancelled")
                    }
                }
            } else if panel.runModal() == .OK, let url = panel.url {
                guard isCurrent(), self.scope == generation else { emitReply("cancelled"); return }
                let ticket = self.publicationQueue.reserveTicket(for: url)
                run(url, attemptToken: attemptToken, destinationTicket: ticket)
            } else {
                emitReply("cancelled")
            }
        }
        func run(_ destination: URL?, attemptToken: UInt64, destinationTicket: DestinationPublicationQueue.Ticket? = nil, isRetryCopy: Bool = false) {
            let pubQueue = self.publicationQueue
            guard isCurrent(), self.scope == generation else {
                if let destinationTicket { pubQueue.cancelTicket(destinationTicket) }
                emitReply("cancelled")
                return
            }
            if request.action == "copy" && !isRetryCopy {
                // Acknowledge ownership immediately before asynchronous PNG rasterization (up to 15s)
                // so JS's 5s transport timeout never reports false failure before copy succeeds (Q25-05).
                emitReply("acknowledged", effectiveAction: "copy")
            }
            let writeToken: PendingFileWrite?
            if let destinationTicket {
                let token = PendingFileWrite(ticket: destinationTicket, queue: pubQueue)
                self.pendingFileWrites.append(token)
                writeToken = token
            } else {
                writeToken = nil
            }
            let initialPasteboardChangeCount = request.action == "copy" ? self.pasteboard.changeCount : nil
            service.prepareData(request) { [weak self, weak webView] result in
                guard let self else {
                    let retirementOutcome: DestinationPublicationQueue.PublicationOutcome
                    if case .failure(let error) = result,
                       !((error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == CocoaError.userCancelled.rawValue) {
                        retirementOutcome = .failed
                    } else {
                        retirementOutcome = .cancelled
                    }
                    writeToken?.retireUnusedTicket(outcome: retirementOutcome)
                    return
                }
                let stillCurrent = isCurrent() && self.scope == generation
                switch result {
                case .success(let data):
                    guard stillCurrent else {
                        writeToken?.tryCancelBeforeWrite()
                        if let writeToken { self.pendingFileWrites.removeAll { $0 === writeToken } }
                        emitReply("cancelled")
                        return
                    }
                    if request.action == "copy" {
                        // Do not let an older diagram copy overwrite a newer diagram copy or external clipboard change.
                        guard self.latestCopyAttemptToken == attemptToken else { emitReply("cancelled"); return }
                        do {
                            let wrote = try DiagramExportService.writeToPasteboard(
                                data,
                                pasteboard: self.pasteboard,
                                expectedChangeCount: initialPasteboardChangeCount
                            )
                            if wrote {
                                notice?.removeFromSuperview()
                                emitReply("copied")
                            } else {
                                emitReply("cancelled")
                            }
                        } catch {
                            presentFailure(error, in: webView, attemptToken: attemptToken)
                        }
                    } else if let destination {
                        // Publish through the shared confirmation-ordered DestinationPublicationQueue using
                        // the ticket reserved at panel confirmation so an older slow rasterization can never
                        // overwrite a newer confirmed export or an unrelated file created after confirmation (H8-06, Q9-05, Q11-17, Q12-01, Q22-01).
                        let useCustomWriter = self.hasCustomFileWriter
                        let customWriter = self.fileWriter
                        let beforeWriteHook = self.beforeDestinationWriteHookForTesting
                        let destProvider = self.saveDestinationProviderForTesting
                        let replaceConfirmProvider = self.replacementConfirmationProviderForTesting
                        let detachedPresenter = self.detachedFailurePresenterForTesting
                        let exportAction = request.action
                        let originalScope = UUID(uuidString: generation)
                        // R41 F-18: Capture a weak owner window on the main thread BEFORE enqueueing
                        // onto the off-main destination publication queue so replacement prompts present
                        // as a document sheet instead of blocking unrelated windows with runModal().
                        weak var capturedHostWindow: NSWindow? = webView?.window
                        let activeToken = writeToken ?? {
                            let fallback = PendingFileWrite(ticket: pubQueue.reserveTicket(for: destination), queue: pubQueue)
                            self.pendingFileWrites.append(fallback)
                            return fallback
                        }()
                        guard let claimedTicket = activeToken.takeTicketForEnqueue() else {
                            self.pendingFileWrites.removeAll { $0 === activeToken }
                            emitReply("cancelled")
                            return
                        }

                        func resolveEffectiveExpectationAsync(
                            targetURL: URL,
                            expectation: DestinationExpectation,
                            selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot?,
                            hostWindow: NSWindow?,
                            completion: @escaping (Result<DestinationExpectation, Error>) -> Void
                        ) {
                            pubQueue.resolveEffectiveExpectationAsync(
                                targetURL: targetURL,
                                expectation: expectation,
                                selfPublishedRevision: selfPublishedRevision,
                                hostWindow: hostWindow,
                                confirmationProvider: replaceConfirmProvider,
                                rejectAsDestinationChangedOnDecline: true,
                                completion: completion
                            )
                        }

                        func publishBytes(
                            _ bytes: Data,
                            to targetURL: URL,
                            expectation: DestinationExpectation,
                            selfPublishedRevision: BoundedFileReader.FileRevisionSnapshot?
                        ) throws -> BoundedFileReader.FileRevisionSnapshot? {
                            if expectation == .captureTimedOut {
                                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                            }
                            if case .unconfirmedExisting(let observed) = expectation {
                                guard let selfPublishedRevision, selfPublishedRevision == observed else {
                                    throw DestinationPublicationError.destinationChanged
                                }
                            }
                            if useCustomWriter {
                                try customWriter(bytes, targetURL)
                                return PrivateFileWriter.lstatRevision(at: targetURL)
                            }
                            beforeWriteHook?(targetURL)
                            return try DiagramExportService.writeWithExpectation(
                                bytes,
                                to: targetURL,
                                expectation: expectation,
                                selfPublishedRevision: selfPublishedRevision
                            )
                        }

                        func makePreservedConflictAction(
                            preservedURL: URL,
                            isHidden: Bool,
                            hostWindow: NSWindow?
                        ) -> (title: String, guidance: String, action: () -> Void) {
                            let title = isHidden ? "Save Preserved Copy…" : "Reveal Preserved Copy"
                            let guidance = isHidden
                                ? "Another save changed the destination during export. The other saved file was preserved locally in a hidden temporary file. Save a visible copy so you do not lose it."
                                : "Another save changed the destination during export. The other saved file was preserved alongside it."
                            let revealHandler = self.revealPreservedFileHandlerForTesting ?? { url in
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                            let action: () -> Void = {
                                if !isHidden {
                                    revealHandler(preservedURL)
                                    return
                                }
                                let chosenURL: URL?
                                if let destProvider {
                                    chosenURL = destProvider("Preserved-Copy." + exportAction)
                                } else {
                                    let panel = NSSavePanel()
                                    panel.nameFieldStringValue = "Preserved-Copy." + exportAction
                                    panel.allowedFileTypes = [exportAction]
                                    if let hostWindow, hostWindow.isVisible {
                                        panel.beginSheetModal(for: hostWindow) { response in
                                            guard response == .OK, let target = panel.url else { return }
                                            // R42 F-06 & R45 Host F-08: Relocate/stream preserved copy off-main
                                            // and register with the quit gate so quitting waits for completion.
                                            let writeTicket = DestinationPublicationQueue.shared.beginExternalConfirmedWrite()
                                            PrivateFileWriter.savePreservedConflictFileAsync(from: preservedURL, to: target) { result in
                                                switch result {
                                                case .success:
                                                    DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: true)
                                                case .failure:
                                                    revealHandler(preservedURL)
                                                    DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: false)
                                                }
                                            }
                                        }
                                        return
                                    }
                                    chosenURL = (panel.runModal() == .OK) ? panel.url : nil
                                }
                                guard let target = chosenURL else { return }
                                let writeTicket = DestinationPublicationQueue.shared.beginExternalConfirmedWrite()
                                PrivateFileWriter.savePreservedConflictFileAsync(from: preservedURL, to: target) { result in
                                    switch result {
                                    case .success:
                                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: true)
                                    case .failure:
                                        revealHandler(preservedURL)
                                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: false)
                                    }
                                }
                            }
                            return (title, guidance, action)
                        }

                        func presentDetachedWriteFailure(_ writeError: Error, preparedData: Data) {
                            // R42 F-07: Capture from cached preferences so error UI never stalls on main.
                            let incident = ErrorFeedback.capture(.diagramExport, error: writeError, scope: originalScope, stage: "export-diagram", useCachedPreferences: true)
                            if let pubErr = writeError as? DestinationPublicationError,
                               let preservedURL = pubErr.preservedConflictFileURL {
                                let recovery = makePreservedConflictAction(
                                    preservedURL: preservedURL,
                                    isHidden: pubErr.isPreservedConflictHidden,
                                    hostWindow: nil
                                )
                                self.preservedConflictObserverForTesting?(preservedURL, pubErr.isPreservedConflictHidden, recovery.title, recovery.action)
                                if let detachedPresenter {
                                    detachedPresenter(incident, recovery.title, recovery.action)
                                } else {
                                    ErrorFeedback.present(incident, guidance: recovery.guidance, recoveryTitle: recovery.title, recovery: recovery.action)
                                }
                                return
                            }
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
                                let retryTicket = pubQueue.reserveTicket(for: retryDestination)
                                pubQueue.enqueueConfirmedWriteWithExpectation(ticket: retryTicket, to: retryDestination) { isSuperseded, expectation, selfPubRev, done in
                                    guard !isSuperseded() else {
                                        done(.superseded, nil)
                                        return
                                    }
                                    resolveEffectiveExpectationAsync(
                                        targetURL: retryDestination,
                                        expectation: expectation,
                                        selfPublishedRevision: selfPubRev,
                                        hostWindow: nil
                                    ) { resolved in
                                        let retryResult: Result<BoundedFileReader.FileRevisionSnapshot?, Error>
                                        switch resolved {
                                        case .failure(let err):
                                            retryResult = .failure(err)
                                        case .success(let effectiveExpectation):
                                            guard !isSuperseded() else {
                                                done(.superseded, nil)
                                                return
                                            }
                                            retryResult = Result { try publishBytes(preparedData, to: retryDestination, expectation: effectiveExpectation, selfPublishedRevision: selfPubRev) }
                                        }
                                        switch retryResult {
                                        case .success(let rev):
                                            done(.succeeded, rev)
                                        case .failure(let retryError):
                                            let isCancelled = (retryError as NSError).domain == NSCocoaErrorDomain && (retryError as NSError).code == CocoaError.userCancelled.rawValue
                                            done(isCancelled ? .cancelled : .failed, nil)
                                            if !isCancelled {
                                                DispatchQueue.main.async {
                                                    presentDetachedWriteFailure(retryError, preparedData: preparedData)
                                                }
                                            }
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

                        pubQueue.enqueueConfirmedWriteWithExpectation(ticket: claimedTicket, to: destination) { [weak self, weak webView, weak capturedHostWindow] isSuperseded, expectation, selfPubRev, done in
                            guard !isSuperseded(), activeToken.tryClaimForWrite() else {
                                done(isSuperseded() ? .superseded : .cancelled, nil)
                                DispatchQueue.main.async {
                                    self?.pendingFileWrites.removeAll { $0 === activeToken }
                                    emitReply("cancelled")
                                }
                                return
                            }
                            let hostWindow: NSWindow? = capturedHostWindow
                            resolveEffectiveExpectationAsync(
                                targetURL: destination,
                                expectation: expectation,
                                selfPublishedRevision: selfPubRev,
                                hostWindow: hostWindow
                            ) { resolved in
                                let writeResult: Result<BoundedFileReader.FileRevisionSnapshot?, Error>
                                switch resolved {
                                case .failure(let err):
                                    writeResult = .failure(err)
                                case .success(let effectiveExpectation):
                                    guard !isSuperseded() else {
                                        done(.superseded, nil)
                                        DispatchQueue.main.async {
                                            self?.pendingFileWrites.removeAll { $0 === activeToken }
                                            emitReply("cancelled")
                                        }
                                        return
                                    }
                                    writeResult = Result { try publishBytes(data, to: destination, expectation: effectiveExpectation, selfPublishedRevision: selfPubRev) }
                                }
                                switch writeResult {
                                case .success(let rev):
                                    done(.succeeded, rev)
                                case .failure(let error):
                                    let isCancelled = (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == CocoaError.userCancelled.rawValue
                                    done(isCancelled ? .cancelled : .failed, nil)
                                }
                                DispatchQueue.main.async {
                                    self?.pendingFileWrites.removeAll { $0 === activeToken }
                                    let currentAfterWrite = (self != nil) && isCurrent() && self?.scope == generation
                                    switch writeResult {
                                    case .success:
                                        if currentAfterWrite {
                                            notice?.removeFromSuperview()
                                        }
                                        emitReply("saved")
                                    case .failure(let error):
                                        if (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == CocoaError.userCancelled.rawValue {
                                            emitReply("cancelled")
                                        } else if let self, currentAfterWrite, let view = webView {
                                            presentFailure(error, in: view, attemptToken: attemptToken)
                                        } else {
                                            emitReply("failed")
                                            presentDetachedWriteFailure(error, preparedData: data)
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        writeToken?.tryCancelBeforeWrite()
                        if let writeToken { self.pendingFileWrites.removeAll { $0 === writeToken } }
                        emitReply("cancelled")
                    }
                case .failure(let error):
                    let isUserCancelled = (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == CocoaError.userCancelled.rawValue
                    // Classify non-cancellation preparation/rasterization errors as `.failed` before
                    // retiring the confirmed destination ticket so quit-time drain reports the failure (Q15-02).
                    writeToken?.tryCancelBeforeWrite(outcome: isUserCancelled ? .cancelled : .failed)
                    if let writeToken { self.pendingFileWrites.removeAll { $0 === writeToken } }
                    if isUserCancelled {
                        emitReply("cancelled")
                        return
                    }
                    guard stillCurrent else { emitReply("cancelled"); return }
                    // Drop superseded copy failures so an older diagram never shows a dead retry after a newer copy won.
                    if request.action == "copy" && self.latestCopyAttemptToken != attemptToken {
                        emitReply("cancelled")
                        return
                    }
                    presentFailure(error, in: webView, attemptToken: attemptToken)
                }
            }
        }
        func presentFailure(_ error: Error, in view: WKWebView?, attemptToken: UInt64) {
            if request.action == "copy" && self.latestCopyAttemptToken != attemptToken {
                emitReply("cancelled")
                return
            }
            emitReply("failed")
            guard let targetView = weakNoticeContainer ?? view, isCurrent(), self.scope == generation else { return }
            // R42 F-07: Always capture from cached preferences on main-thread diagram failure presentation.
            let incident = ErrorFeedback.capture(.diagramExport, error: error, scope: UUID(uuidString: generation), useCachedPreferences: true)
            if let pubErr = error as? DestinationPublicationError,
               let preservedURL = pubErr.preservedConflictFileURL {
                let isHidden = pubErr.isPreservedConflictHidden
                let title = isHidden ? "Save Preserved Copy…" : "Reveal Preserved Copy"
                let guidance = isHidden
                    ? "Another save changed the destination during export. The other saved file was preserved locally in a hidden temporary file. Save a visible copy so you do not lose it."
                    : "Another save changed the destination during export. The other saved file was preserved alongside it."
                let revealHandler = self.revealPreservedFileHandlerForTesting ?? { url in
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                let destProvider = self.saveDestinationProviderForTesting
                let exportExt = request.action
                weak var weakWindow = view?.window
                weak var mountedNotice: IncidentNotice?
                let recoverAction: () -> Void = {
                    if !isHidden {
                        revealHandler(preservedURL)
                        return
                    }
                    let chosenURL: URL?
                    if let destProvider {
                        chosenURL = destProvider("Preserved-Copy." + exportExt)
                    } else {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "Preserved-Copy." + exportExt
                        panel.allowedFileTypes = [exportExt]
                        if let w = weakWindow, w.isVisible {
                            panel.beginSheetModal(for: w) { response in
                                guard response == .OK, let target = panel.url else { return }
                                // R42 F-06 & R45 Host F-08: Relocate/stream preserved copy off-main
                                // and register with the quit gate; keep retry action until success.
                                let writeTicket = DestinationPublicationQueue.shared.beginExternalConfirmedWrite()
                                PrivateFileWriter.savePreservedConflictFileAsync(from: preservedURL, to: target) { result in
                                    switch result {
                                    case .success:
                                        mountedNotice?.removeFromSuperview()
                                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: true)
                                    case .failure:
                                        revealHandler(preservedURL)
                                        DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: false)
                                    }
                                }
                            }
                            return
                        }
                        chosenURL = (panel.runModal() == .OK) ? panel.url : nil
                    }
                    guard let target = chosenURL else { return }
                    let writeTicket = DestinationPublicationQueue.shared.beginExternalConfirmedWrite()
                    PrivateFileWriter.savePreservedConflictFileAsync(from: preservedURL, to: target) { result in
                        switch result {
                        case .success:
                            mountedNotice?.removeFromSuperview()
                            DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: true)
                        case .failure:
                            revealHandler(preservedURL)
                            DestinationPublicationQueue.shared.finishExternalConfirmedWrite(writeTicket, succeeded: false)
                        }
                    }
                }
                self.preservedConflictObserverForTesting?(preservedURL, isHidden, title, recoverAction)
                let attached = IncidentNotice.attach(
                    to: targetView,
                    incident: incident,
                    guidance: guidance,
                    recoveryTitle: title,
                    recovery: recoverAction,
                    dismissesOnRecovery: false,
                    attemptSequence: initialSequence,
                    noticeGroupKey: "preserved-conflict-diagram-\(UUID().uuidString)"
                )
                mountedNotice = attached
                notice = attached
                self.trackNotice(attached)
                return
            }
            let nsError = error as NSError
            let invalid = nsError.domain == "DiagramExport" && nsError.code == 1
            let title = Self.failureRecoveryTitle(for: error, action: request.action)
            let attached = IncidentNotice.attach(to: targetView, incident: incident, recoveryTitle: title, recovery: { [weak self] in
                guard let self, isCurrent(), self.scope == generation else { return }
                if invalid {
                    reload()
                } else if request.action == "copy" {
                    // Explicitly signal native retry reactivation before reusing this request ID
                    // without advancing `lastExternalRequestID` (W24-10, W25-07).
                    emitReply("retrying", effectiveAction: "copy")
                    self.nextCopyAttemptToken &+= 1
                    let retryToken = self.nextCopyAttemptToken
                    self.latestCopyAttemptToken = retryToken
                    run(nil, attemptToken: retryToken, isRetryCopy: true)
                } else {
                    chooseDestination(attemptToken: attemptToken, isRetry: true)
                }
            }, attemptSequence: initialSequence, noticeGroupKey: "diagram-export")
            notice = attached
            self.trackNotice(attached)
        }
        if request.action == "copy" { run(nil, attemptToken: initialCopyAttempt) } else { chooseDestination(attemptToken: initialCopyAttempt) }
    }
}
