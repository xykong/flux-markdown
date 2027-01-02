import Cocoa
import QuickLookUI
import os.log
import WebKit
import SwiftUI

final class QuickLookDoubleClickGestureRecognizer: NSClickGestureRecognizer {
    override func canPrevent(_ preventedGestureRecognizer: NSGestureRecognizer) -> Bool {
        if preventedGestureRecognizer is NSPanGestureRecognizer {
            return false
        }
        // Preserve WebKit's own click, press, and text-selection recognizers inside the WebView
        // while still preventing double-click gestures on ancestor Quick Look host views.
        if let myView = view, let otherView = preventedGestureRecognizer.view,
           otherView === myView || otherView.isDescendant(of: myView) {
            return false
        }
        return super.canPrevent(preventedGestureRecognizer)
    }
}

enum QuickLookFindShortcut {
    static func isShowFindAction(_ sender: Any?) -> Bool {
        let tag = (sender as? NSMenuItem)?.tag ?? (sender as? NSControl)?.tag
        return tag == NSTextFinder.Action.showFindInterface.rawValue
    }
    static func matches(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        return modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "f"
    }
}

/// A circular bordered button draws its icon in the label colour while it is off and
/// ignores contentTintColor, so the paused Follow icon carries its orange in the image.
enum FollowButtonIcon {
    static func systemName(for look: QuickLookFollowState.ButtonLook) -> String {
        look == .paused ? "pause.fill" : "arrow.down.to.line"
    }

    static func paused(_ image: NSImage?) -> NSImage? {
        guard #available(macOS 12.0, *) else { return image }
        return image?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemOrange])) ?? image
    }
}

// Subclass WKWebView to intercept mouse events and prevent them from bubbling up 
// to the QuickLook host, which would otherwise trigger "Open with default app".
class InteractiveWebView: NativeMagnifyingWebView {
    var searchShortcutHandler: (() -> Void)?
    var copyAsMarkdownHandler: (() -> Void)?
    var copyAsMarkdownEnabled: (() -> Bool)?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        if copyAsMarkdownEnabled?() == true {
            QuickLookContextMenu.insertCopyAsMarkdown(into: menu, target: self, action: #selector(copySelectionAsMarkdown(_:)))
        }
        QuickLookContextMenu.flattenSpeech(in: menu)
    }

    @objc func copySelectionAsMarkdown(_ sender: Any?) { copyAsMarkdownHandler?() }

    override func performTextFinderAction(_ sender: Any?) {
        if QuickLookFindShortcut.isShowFindAction(sender), let searchShortcutHandler {
            searchShortcutHandler()
            return
        }
        super.performTextFinderAction(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if QuickLookFindShortcut.matches(event), let searchShortcutHandler {
            searchShortcutHandler()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "InteractiveWebView")

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        return true
    }

    override var mouseDownCanMoveWindow: Bool {
        return false
    }
    
    override var acceptsFirstResponder: Bool {
        return super.acceptsFirstResponder
    }
    

}

enum QuickLookReloadOutcome: Equatable {
    case succeeded
    case failed
    case cancelled
}

private final class ReadCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

public class PreviewViewController: NSViewController, QLPreviewingController, WKNavigationDelegate, WKScriptMessageHandler {

    var statusLabel: NSTextField!
    var webView: InteractiveWebView?
    private var truncationNotice: NSTextField?
    private let errorRegistry = RendererErrorRegistry()
    private let blockCopyBridge = BlockCopyBridge()
    private var selectionCopyHostVisible = false
    private var selectionCopyEnabled: Bool {
        SelectionCopyBridge.enabled(expanded: currentPreviewMode != .compact, visible: selectionCopyHostVisible,
                                    fileExtension: currentURL?.pathExtension)
    }
    private let diagramExportBridge = DiagramExportBridge()
    private var diagnosticAttempt = UUID()
    private var documentGeneration = 0
    private var webViewEpoch = 0
    private var loadNavigationGeneration: UInt64 = 0
    /// R42 F-12: Tracks a navigation generation that already expired on handshake timeout so
    /// late `didFinish` / `didStartProvisionalNavigation` callbacks cannot re-arm its deadline.
    private var timedOutNavigationGeneration: UInt64?
    private weak var activeRendererNavigation: WKNavigation?
    private var activeCopyGeneration: String = ""
    private var pendingZoomToApplyAfterHandshake: CGFloat? = nil
    private var activeImageResourceGeneration = 0
    private var dismissedImageFailureGeneration: Int?
    private var pendingPrepare: (version: Int, handler: (Error?) -> Void)?
    private var initialPreparationInFlight = false
    private var pendingFollowReloadAfterPrepare = false
    private var pendingReloadCompletionsAfterPrepare: [(QuickLookReloadOutcome) -> Void] = []
    private var pendingHandshakeReloadCompletions: [(QuickLookReloadOutcome) -> Void] = []
    private var lastCommittedPreviewContent: String? = nil
    private var lastCommittedWindowStartByte: UInt64 = 0
    private var lastCommittedWindowOmitsLeadingContent = false
    private var rendererNeedsReload = false
    /// R42 F-03: Unknown (`nil`) until `isSymbolicLink` has been sampled for this document so a
    /// pre-metadata prepare timeout does not treat an originally selected symlink as a regular file.
    private var currentURLOriginallySymlink: Bool? = nil
    /// Test-injectable default preference provider used during initialization (defaults to `AppearancePreference.shared`).
    internal static var defaultAppearancePreferencesProvider: () -> AppearancePreference = { .shared }
    /// Test-injectable localization bootstrapper so XCTests never write `AppleLanguages` into `UserDefaults.standard` (B5-36).
    internal static var localizationBootstrapper: (String) -> Void = { LocalizationManager.bootstrap(initialPreference: $0) }
    /// Test-injectable preference instance (initialized from `defaultAppearancePreferencesProvider`).
    internal var appearancePreferences: AppearancePreference = PreviewViewController.defaultAppearancePreferencesProvider()
    /// Test-injectable opener for "Open in FluxMarkdown" reading handoffs (defaults to `SearchLaunchClient.openForReading`).
    private var customReadingDocumentOpener: ((URL, @escaping (Bool) -> Void) -> Void)?
    internal var readingDocumentOutcomeOpener: ((URL, @escaping (SearchLaunchOutcome) -> Void) -> Void)?
    internal var readingDocumentOpener: (URL, @escaping (Bool) -> Void) -> Void {
        get { customReadingDocumentOpener ?? SearchLaunchClient.openForReading }
        set { customReadingDocumentOpener = newValue }
    }
    private func performReadingDocumentOpen(_ url: URL, completion: @escaping (SearchLaunchOutcome) -> Void) {
        if let outcomeOpener = readingDocumentOutcomeOpener {
            outcomeOpener(url, completion)
        } else if let boolOpener = customReadingDocumentOpener {
            boolOpener(url) { completion($0 ? .confirmed : .failed) }
        } else {
            SearchLaunchClient.openForReadingWithOutcome(url, completion: completion)
        }
    }
    /// Test-injectable revealer for "Reveal in Finder" recovery actions (Q9-10, Q22-35).
    private var customFileRevealerForTesting: ((URL) -> Void)?
    internal var fileRevealer: (URL) -> Void {
        get {
            if let custom = customFileRevealerForTesting { return custom }
            return { [weak self] url in
                self?.revealDocumentInFinderWithRecovery(url)
            }
        }
        set {
            customFileRevealerForTesting = newValue
        }
    }
    /// Optional testing hooks for async Reveal in Finder recovery inside Quick Look (Q22-35).
    internal var finderRevealInspectorForTesting: ((URL) -> DocumentFinderReveal.Inspection)?
    internal var finderRevealActivateForTesting: (([URL]) -> Void)?
    internal var finderRevealOpenFolderForTesting: ((URL) -> Bool)?
    internal var finderRevealCopyTextWriterForTesting: ((String) -> Bool)?

    private func revealDocumentInFinderWithRecovery(_ url: URL, onRevealed: (() -> Void)? = nil) {
        let capturedDocGen = documentGeneration
        let inspector = finderRevealInspectorForTesting ?? { DocumentFinderReveal.inspect($0) }
        let activate = finderRevealActivateForTesting ?? { NSWorkspace.shared.activateFileViewerSelecting($0) }
        let openFolder = finderRevealOpenFolderForTesting ?? { NSWorkspace.shared.open($0) }
        let copyWriter = finderRevealCopyTextWriterForTesting
        let realPathWriter: (String) -> Bool = copyWriter ?? { SafePasteboard.write($0) }
        DocumentFinderReveal.revealAsync(
            url,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return self.documentGeneration == capturedDocGen && self.currentURL == url
            },
            inspector: inspector,
            activateFileViewer: activate
        ) { [weak self] outcome in
            guard let self, self.documentGeneration == capturedDocGen else { return }
            if outcome == .revealed {
                onRevealed?()
                return
            }
            guard let failure = DocumentFinderReveal.failurePresentation(
                for: outcome,
                originalURL: url,
                openFolder: openFolder,
                onFolderOpenFailure: { [weak self] failedURL in
                    guard let self, self.documentGeneration == capturedDocGen else { return }
                    let folderInc = self.errorRegistry.nativeFailure(.link, reason: .resourceUnavailable, stage: "reveal-finder")
                    IncidentNotice.attachCopyLinkFailure(
                        to: self.view,
                        incident: folderInc,
                        text: failedURL.path,
                        guidance: DocumentFinderReveal.finderGuidanceKey,
                        recoveryTitleKey: "Copy Document Path",
                        failureMessageKey: "Could not copy the document path. Select it below to copy manually.",
                        revealSelectableImmediately: false,
                        writer: realPathWriter
                    )
                },
                onCopyFailure: { [weak self] failedURL in
                    guard let self, self.documentGeneration == capturedDocGen else { return }
                    // R41 F-13: Report clipboard copy failure as `.copy` / `finder-copy-path`
                    // with path-specific guidance rather than `.fileRead` ("Document could not be opened").
                    let copyInc = self.errorRegistry.nativeFailure(.copy, reason: .operationFailed, stage: "finder-copy-path")
                    IncidentNotice.attachCopyLinkFailure(
                        to: self.view,
                        incident: copyInc,
                        text: failedURL.path,
                        guidance: "Could not copy the document path. Select it below to copy manually.",
                        recoveryTitleKey: "Copy Document Path",
                        failureMessageKey: "Could not copy the document path. Select it below to copy manually.",
                        revealSelectableImmediately: true,
                        writer: realPathWriter
                    )
                }
            ) else { return }
            let revealIncident = self.errorRegistry.nativeFailure(.fileRead, error: failure.error, reason: failure.reason, stage: "reveal-finder")
            let action: () -> Void
            if failure.recoveryTitle == "Copy Document Path", let copyWriter {
                action = { [weak self] in
                    guard let self, self.documentGeneration == capturedDocGen else { return }
                    if !copyWriter(url.path) {
                        let copyInc = self.errorRegistry.nativeFailure(.copy, reason: .operationFailed, stage: "finder-copy-path")
                        IncidentNotice.attachCopyLinkFailure(
                            to: self.view,
                            incident: copyInc,
                            text: url.path,
                            guidance: "Could not copy the document path. Select it below to copy manually.",
                            recoveryTitleKey: "Copy Document Path",
                            failureMessageKey: "Could not copy the document path. Select it below to copy manually.",
                            revealSelectableImmediately: true,
                            writer: copyWriter
                        )
                    }
                }
            } else {
                action = failure.recoveryAction
            }
            IncidentNotice.attach(
                to: self.view,
                incident: revealIncident,
                guidance: failure.guidance,
                recoveryTitle: failure.recoveryTitle,
                recovery: action,
                dismissesOnRecovery: false,
                preserveOtherKinds: true
            )
        }
    }
    /// Test-injectable runner for `callAsyncJavaScript` in `renderPendingMarkdown`.
    internal var asyncScriptRunnerForTesting: ((String, @escaping (Result<Any, Error>) -> Void) -> Void)?
    /// Test-injectable hook called during background image analysis before hopping back to MainActor (S5-06).
    internal var beforeImageAnalysisCompleteForTesting: (() -> Void)?
    /// Test-injectable handshake timeout override for deterministic stall tests (S5-04).
    internal var handshakeTimeoutIntervalForTesting: TimeInterval?
    /// Test-only flag suppressing real WebKit `rendererReady` handshakes so handshake-timeout
    /// tests stay deterministic even when the shared WKProcessPool is already warm.
    internal var suppressRendererReadyForTesting = false
    /// Test-injectable post-handshake render timeout override for deterministic stall tests (S2-04).
    internal var renderTimeoutIntervalForTesting: TimeInterval?
    private final class RenderSubmissionOwner {
        let renderVersion: Int
        let documentGeneration: Int
        let url: URL?
        let stagedFeedbackGeneration: String
        let submittedContent: String?
        let submittedWindowStartByte: UInt64
        let isAutomaticFollowTail: Bool
        let followSession: UUID?
        private var deadlineWorkItem: DispatchWorkItem?
        private var probeWorkItem: DispatchWorkItem?
        private var onTimeout: (() -> Void)?
        private var completion: ((QuickLookReloadOutcome) -> Void)?
        private(set) var isSettled = false
        /// R45 F-01: True once `cancelPendingRender` has been dispatched for this exact submission so
        /// an arriving async render callback cannot promote B using a page-wide `completed` status
        /// that may actually describe the restored previous page A.
        var awaitingCancellationReply = false
        /// R45 F-03: True when the user dismissed the `selection-deferred` notice for this exact
        /// candidate revision while a retry was already in flight, suppressing notice reattachment.
        var dismissedWhileDeferred = false

        init(
            renderVersion: Int,
            documentGeneration: Int,
            url: URL?,
            stagedFeedbackGeneration: String,
            submittedContent: String?,
            submittedWindowStartByte: UInt64,
            isAutomaticFollowTail: Bool = false,
            followSession: UUID? = nil,
            completion: ((QuickLookReloadOutcome) -> Void)?
        ) {
            self.renderVersion = renderVersion
            self.documentGeneration = documentGeneration
            self.url = url
            self.stagedFeedbackGeneration = stagedFeedbackGeneration
            self.submittedContent = submittedContent
            self.submittedWindowStartByte = submittedWindowStartByte
            self.isAutomaticFollowTail = isAutomaticFollowTail
            self.followSession = followSession
            self.completion = completion
        }

        func arm(after delay: TimeInterval, onTimeout: @escaping () -> Void) {
            guard !isSettled else { return }
            deadlineWorkItem?.cancel()
            probeWorkItem?.cancel()
            probeWorkItem = nil
            self.onTimeout = onTimeout
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isSettled else { return }
                self.deadlineWorkItem = nil
                self.onTimeout?()
            }
            deadlineWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        func armSelectionProbe(timeout: TimeInterval, onTimeout: @escaping () -> Void) {
            guard !isSettled else { return }
            probeWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isSettled else { return }
                self.probeWorkItem = nil
                onTimeout()
            }
            probeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
        }

        func cancelSelectionProbe() {
            probeWorkItem?.cancel()
            probeWorkItem = nil
        }

        /// Idempotently settles this submission and invokes its completion callback AT MOST ONCE (Q7-01, S2-04).
        func settle(_ outcome: QuickLookReloadOutcome) {
            guard !isSettled else { return }
            isSettled = true
            deadlineWorkItem?.cancel()
            deadlineWorkItem = nil
            probeWorkItem?.cancel()
            probeWorkItem = nil
            onTimeout = nil
            let cb = completion
            completion = nil
            cb?(outcome)
        }

        /// Retires this submission and transfers ownership of its completion closure to a replacement submission.
        func takeCompletionForHandoff() -> ((QuickLookReloadOutcome) -> Void)? {
            guard !isSettled else { return nil }
            isSettled = true
            deadlineWorkItem?.cancel()
            deadlineWorkItem = nil
            probeWorkItem?.cancel()
            probeWorkItem = nil
            onTimeout = nil
            let cb = completion
            completion = nil
            return cb
        }

        func retire(outcome: QuickLookReloadOutcome = .cancelled) {
            settle(outcome)
        }

        deinit {
            deadlineWorkItem?.cancel()
            probeWorkItem?.cancel()
        }
    }

    private final class ReloadReadOwner {
        let version: Int
        let isFollowTailRead: Bool
        let followSession: UUID?
        let physicalPathKey: String
        let physicalSlotToken: PhysicalReloadSlotTracker.SlotToken?
        let physicalSlotTracker: PhysicalReloadSlotTracker?
        let cancellation = ReadCancellationToken()
        private var timeoutWorkItem: DispatchWorkItem?
        private var completion: ((QuickLookReloadOutcome) -> Void)?
        /// R43 F-04: Bind queued forced reloads strictly to this active read owner & Follow
        /// session so retiring a Follow tail read settles or detaches its queued reloads cleanly.
        private var queuedForcedReloadRequested = false
        private var queuedForcedReloadCompletions: [(QuickLookReloadOutcome) -> Void] = []
        private(set) var isSettled = false

        init(
            version: Int,
            physicalPathKey: String,
            isFollowTailRead: Bool = false,
            followSession: UUID? = nil,
            physicalSlotToken: PhysicalReloadSlotTracker.SlotToken? = nil,
            physicalSlotTracker: PhysicalReloadSlotTracker? = nil,
            completion: ((QuickLookReloadOutcome) -> Void)?
        ) {
            self.version = version
            self.physicalPathKey = physicalPathKey
            self.isFollowTailRead = isFollowTailRead
            self.followSession = followSession
            self.physicalSlotToken = physicalSlotToken
            self.physicalSlotTracker = physicalSlotTracker
            self.completion = completion
        }

        func queueForcedReload(completion: ((QuickLookReloadOutcome) -> Void)?) {
            queuedForcedReloadRequested = true
            if let completion {
                queuedForcedReloadCompletions.append(completion)
            }
        }

        func takeQueuedForcedReload() -> (requested: Bool, completions: [(QuickLookReloadOutcome) -> Void]) {
            let requested = queuedForcedReloadRequested
            let completions = queuedForcedReloadCompletions
            queuedForcedReloadRequested = false
            queuedForcedReloadCompletions.removeAll()
            return (requested, completions)
        }

        func armTimeout(after delay: TimeInterval, onTimeout: @escaping () -> Void) {
            guard !isSettled else { return }
            timeoutWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isSettled else { return }
                self.timeoutWorkItem = nil
                onTimeout()
            }
            timeoutWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        func cancelTimeout() {
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
        }

        func settle(_ outcome: QuickLookReloadOutcome) {
            guard !isSettled else { return }
            isSettled = true
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            let cb = completion
            completion = nil
            cb?(outcome)
        }

        func takeCompletionForHandoff() -> ((QuickLookReloadOutcome) -> Void)? {
            guard !isSettled else { return nil }
            isSettled = true
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            let cb = completion
            completion = nil
            return cb
        }

        deinit {
            timeoutWorkItem?.cancel()
        }
    }

    /// Tracks physical in-flight reload/prepare reads independently of logical UI timeouts with
    /// active/stalled quarantine and a serialized healthy reserve lane so timed-out reads on
    /// stalled volumes can never starve unrelated healthy documents (Q14-04, R53 Q-06).
    internal final class PhysicalReloadSlotTracker {
        final class SlotToken: @unchecked Sendable {
            fileprivate enum State { case active, retiredStalled, released }
            fileprivate let pathKey: String
            fileprivate let isReserve: Bool
            fileprivate var state: State = .active
            fileprivate init(pathKey: String, isReserve: Bool) {
                self.pathKey = pathKey
                self.isReserve = isReserve
            }
        }

        static let shared = PhysicalReloadSlotTracker()
        static let sharedPrepare = PhysicalReloadSlotTracker(maxTotalSlots: 4, maxPerPathSlots: 1)
        private let lock = NSLock()
        private let maxTotalSlots: Int
        private let maxPerPathSlots: Int
        private let maxStalledTotal: Int
        private let maxReserveStalled = 1
        private var totalActive = 0
        private var reserveActive = 0
        private var reserveStalled = 0
        private var totalStalled = 0
        private var activeByPath: [String: Int] = [:]
        private var stalledByPath: [String: Int] = [:]
        private var legacyTokensByPath: [String: [SlotToken]] = [:]
        private var capacityWaiters: [(id: UUID, pathKey: String, handler: () -> Void)] = []

        init(maxTotalSlots: Int = 4, maxPerPathSlots: Int = 1, maxStalledTotal: Int? = nil) {
            self.maxTotalSlots = max(1, maxTotalSlots)
            self.maxPerPathSlots = max(1, maxPerPathSlots)
            self.maxStalledTotal = max(self.maxTotalSlots, maxStalledTotal ?? (self.maxTotalSlots * 4))
        }

        private func canAcquireLocked(pathKey: String) -> (canAcquire: Bool, isReserve: Bool) {
            let pathInUse = (activeByPath[pathKey] ?? 0) + (stalledByPath[pathKey] ?? 0)
            guard pathInUse < maxPerPathSlots else { return (false, false) }
            if totalActive < maxTotalSlots && totalStalled < maxStalledTotal {
                return (true, false)
            }
            // R53 Q-06 & R54 Q-01: Keep one serialized healthy reserve lane open for unrelated
            // paths when the stalled quarantine is saturated, while enforcing a hard
            // `maxReserveStalled = 1` cap so repeated reserve timeouts cannot grow physical reads.
            if totalStalled >= maxStalledTotal && reserveActive == 0 && reserveStalled < maxReserveStalled {
                return (true, true)
            }
            return (false, false)
        }

        func tryAcquireToken(pathKey: String) -> SlotToken? {
            lock.lock()
            defer { lock.unlock() }
            let check = canAcquireLocked(pathKey: pathKey)
            guard check.canAcquire else { return nil }
            if check.isReserve {
                reserveActive += 1
            } else {
                totalActive += 1
            }
            activeByPath[pathKey, default: 0] += 1
            return SlotToken(pathKey: pathKey, isReserve: check.isReserve)
        }

        func tryAcquire(pathKey: String) -> Bool {
            guard let token = tryAcquireToken(pathKey: pathKey) else { return false }
            lock.lock()
            legacyTokensByPath[pathKey, default: []].append(token)
            lock.unlock()
            return true
        }

        private var isHardExhaustedLocked: Bool {
            totalStalled >= maxStalledTotal
                && reserveStalled >= maxReserveStalled
                && totalActive == 0
                && reserveActive == 0
        }

        /// True when both the normal stalled quarantine and the single reserve lane are occupied
        /// by timed-out physical workers with no active worker running to release capacity (R58 Q-03).
        var isAdmissionExhausted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return isHardExhaustedLocked
        }

        /// Moves a timed-out or canceled physical read from active admission into stalled
        /// quarantine (at most once), keeping `stalledByPath[pathKey]` occupied to coalesce retries
        /// for the hung path while immediately freeing active capacity and notifying waiters (Q14-04, R58 Q-01, R58 Q-03).
        func markTimedOut(_ token: SlotToken) {
            var toNotify: [() -> Void] = []
            lock.lock()
            if token.state == .active {
                token.state = .retiredStalled
                if token.isReserve {
                    reserveActive = max(0, reserveActive - 1)
                    reserveStalled += 1
                } else {
                    totalActive = max(0, totalActive - 1)
                }
                let rem = (activeByPath[token.pathKey] ?? 1) - 1
                if rem <= 0 {
                    activeByPath.removeValue(forKey: token.pathKey)
                } else {
                    activeByPath[token.pathKey] = rem
                }
                totalStalled += 1
                stalledByPath[token.pathKey, default: 0] += 1
                toNotify = popEligibleWaitersLocked()
                if isHardExhaustedLocked && !capacityWaiters.isEmpty {
                    toNotify.append(contentsOf: capacityWaiters.map(\.handler))
                    capacityWaiters.removeAll()
                }
            }
            lock.unlock()
            for handler in toNotify {
                DispatchQueue.main.async(execute: handler)
            }
        }

        /// Registers a cancellable waiter notified on the main queue once capacity is available
        /// for `pathKey` (Q21-03).
        func addCapacityWaiter(id: UUID, pathKey: String, handler: @escaping () -> Void) {
            lock.lock()
            let availableNow = canAcquireLocked(pathKey: pathKey).canAcquire
            if !availableNow {
                capacityWaiters.append((id: id, pathKey: pathKey, handler: handler))
            }
            lock.unlock()
            if availableNow {
                DispatchQueue.main.async(execute: handler)
            }
        }

        func removeCapacityWaiter(id: UUID) {
            lock.lock()
            capacityWaiters.removeAll { $0.id == id }
            lock.unlock()
        }

        func release(_ token: SlotToken) {
            var toNotify: [() -> Void] = []
            lock.lock()
            switch token.state {
            case .active:
                token.state = .released
                if token.isReserve {
                    reserveActive = max(0, reserveActive - 1)
                } else {
                    totalActive = max(0, totalActive - 1)
                }
                let rem = (activeByPath[token.pathKey] ?? 1) - 1
                if rem <= 0 {
                    activeByPath.removeValue(forKey: token.pathKey)
                } else {
                    activeByPath[token.pathKey] = rem
                }
                toNotify = popEligibleWaitersLocked()
            case .retiredStalled:
                token.state = .released
                totalStalled = max(0, totalStalled - 1)
                if token.isReserve {
                    reserveStalled = max(0, reserveStalled - 1)
                }
                let rem = (stalledByPath[token.pathKey] ?? 1) - 1
                if rem <= 0 {
                    stalledByPath.removeValue(forKey: token.pathKey)
                } else {
                    stalledByPath[token.pathKey] = rem
                }
                toNotify = popEligibleWaitersLocked()
            case .released:
                break
            }
            lock.unlock()
            for handler in toNotify {
                DispatchQueue.main.async(execute: handler)
            }
        }

        func release(pathKey: String) {
            lock.lock()
            var legacy = legacyTokensByPath[pathKey] ?? []
            let token = legacy.isEmpty ? nil : legacy.removeFirst()
            if legacy.isEmpty {
                legacyTokensByPath.removeValue(forKey: pathKey)
            } else {
                legacyTokensByPath[pathKey] = legacy
            }
            lock.unlock()
            if let token {
                release(token)
            }
        }

        private func popEligibleWaitersLocked() -> [() -> Void] {
            guard !capacityWaiters.isEmpty else { return [] }
            var toNotify: [() -> Void] = []
            var remainingWaiters: [(id: UUID, pathKey: String, handler: () -> Void)] = []
            for waiter in capacityWaiters {
                if canAcquireLocked(pathKey: waiter.pathKey).canAcquire {
                    toNotify.append(waiter.handler)
                } else {
                    remainingWaiters.append(waiter)
                }
            }
            capacityWaiters = remainingWaiters
            return toNotify
        }

        func activeCount(for pathKey: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return (activeByPath[pathKey] ?? 0) + (stalledByPath[pathKey] ?? 0)
        }

        var totalActiveCount: Int {
            lock.lock(); defer { lock.unlock() }
            return totalActive + reserveActive + totalStalled
        }

        var countsForTesting: (active: Int, stalled: Int, reserve: Int) {
            lock.lock(); defer { lock.unlock() }
            return (totalActive, totalStalled, reserveActive)
        }
    }

    /// Per-document monotonic gate preventing late async `scrollY` replies from an older preview
    /// lifecycle from overwriting a newer document's saved reading position (Q14-15).
    private final class LegacyScrollSaveGate {
        private let lock = NSLock()
        private var sequence: UInt64 = 0

        func beginSave() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            sequence &+= 1
            return sequence
        }

        func invalidate() {
            lock.lock()
            sequence &+= 1
            lock.unlock()
        }

        func isCurrent(_ seq: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return sequence == seq
        }
    }

    private enum PreviewFileSizeState: Equatable {
        case unknown
        case stable(UInt64)
        case unstable(lastObserved: UInt64)
        case failed
    }

    private let renderTimeoutInterval: TimeInterval = 20.0
    private let fileReadTimeoutInterval: TimeInterval = 15.0
    private let imageAnalysisTimeoutInterval: TimeInterval = 15.0
    private let followStatusPollTimeoutInterval: TimeInterval = 5.0
    private let waitingLinesProbeTimeoutInterval: TimeInterval = 5.0
    /// Test-injectable timeout for the selection status probe during render deadline checks (Q7-03).
    internal var selectionProbeTimeoutForTesting: TimeInterval?
    /// Test-injectable timeouts and hooks for read, analysis, metadata, and Follow probes (Q12-04, Q12-05, Q12-12, Q13-15).
    internal var fileReadTimeoutIntervalForTesting: TimeInterval?
    internal var imageAnalysisTimeoutIntervalForTesting: TimeInterval?
    internal var followStatusPollTimeoutForTesting: TimeInterval?
    internal var waitingLinesProbeTimeoutForTesting: TimeInterval?
    internal var prepareFileReaderForTesting: ((URL, Int, @escaping () -> Bool) throws -> PreviewFileReader.Snapshot)?
    internal var prepareFileReaderWithPolicyForTesting: ((URL, Int, Bool, @escaping () -> Bool) throws -> PreviewFileReader.Snapshot)?
    internal var reloadFileReaderForTesting: ((URL, Int, Bool, PreviewFileRevision?, PreviewFileReader.Snapshot?, Bool, Bool, @escaping () -> Bool) throws -> PreviewFileReader.Snapshot?)?
    /// Test hook invoked only when the production reload path proceeds past metadata filtering to a content read (Q16-01).
    internal var onProductionContentReadAttemptForTesting: (() -> Void)?
    internal var metadataLookupForTesting: ((URL) -> (isSymlink: Bool, canonicalPath: String))?
    internal var waitingLinesRevisionProviderForTesting: ((URL) throws -> PreviewFileRevision)?
    /// Test-injectable runner for `evaluateJavaScript` in `renderSourceView` and selection probe (Q7-03).
    internal var evalScriptRunnerForTesting: ((String, @escaping (Any?, Error?) -> Void) -> Void)?
    /// Test-injectable opener for GitHub repository link clicks (Q7-16).
    internal var githubRepositoryOpenerForTesting: ((@escaping (Bool) -> Void) -> Void)?
    /// Outcome-aware test-injectable opener for GitHub repository link clicks distinguishing
    /// `.unconfirmedTimeout` from `.failed` (Q26-12).
    internal var githubRepositoryOutcomeOpenerForTesting: ((@escaping (SearchLaunchOutcome) -> Void) -> Void)?
    /// Test-injectable opener for external HTTP/HTTPS URL clicks (Q11-21).
    internal var externalURLOpenerForTesting: ((URL) -> Bool)?
    /// Injectable physical concurrency slot tracker for stalled reload isolation tests (Q14-04).
    internal var physicalReloadTracker: PhysicalReloadSlotTracker = .shared
    /// Injectable physical concurrency slot tracker bounding prepare metadata/read work (Q22-11).
    internal var physicalPrepareTracker: PhysicalReloadSlotTracker = .sharedPrepare
    private var pendingPrepareSlotWaiterID: UUID?
    private var pendingPrepareSlotWaitTracker: PhysicalReloadSlotTracker?
    /// Configurable bound on consecutive selection-extended render deadline cycles (Q22-18).
    internal var maxSelectionDeferralCyclesForTesting: Int?
    private let defaultMaxSelectionDeferralCycles = 2
    private var activeRenderOwner: RenderSubmissionOwner?
    private var activeReloadReadOwner: ReloadReadOwner?
    private struct StagedCommittedSnapshot {
        let generation: String
        let renderVersion: Int
        let isSameScopeAppend: Bool
        let content: String
        let windowStartByte: UInt64
        let windowOmitsLeadingContent: Bool
        let windowEndByte: UInt64
        let windowStartLine: Int
        let windowStartLineUnknown: Bool
        let fileSize: UInt64
        let readLimit: Int
        let isTruncated: Bool
        let hasIncompleteTrailingSequence: Bool
        let showCopyButtons: Bool
        /// R44 F-03: Exact preference snapshot and monotonic revision submitted with this render so
        /// committed preference state advances ONLY when the DOM actually commits.
        let renderingPreferences: WebRendererHost.RenderingPreferences
        let renderingPreferenceRevision: UInt64
        let imageResourceGeneration: Int?
        let retiresImageResources: Bool
        let isAutomaticFollowTail: Bool
        let followSession: UUID?
        let unreadableImageCause: UnreadableImageCause?
        let revision: PreviewFileRevision?
        let tailSnapshot: PreviewFileReader.Snapshot?
        /// R41 F-09: Canonical path committed alongside this rendered DOM so retargeting a symlink
        /// never shifts native reading-position validation ahead of a committed replacement render.
        let canonicalPath: String?
        /// R43 F-05: Read-bound canonical base directory matching `canonicalPath` (or captured
        /// parent directory for a leaf symlink) so image analysis stays bound to the read directory.
        let canonicalBaseDirectory: URL?
    }
    private var stagedCommittedSnapshot: StagedCommittedSnapshot?
    private var lastCommittedPreviewRevision: PreviewFileRevision?
    private var lastCommittedTailSnapshot: PreviewFileReader.Snapshot?
    /// Tracks an uncommitted disk revision suppressed while text remained selected so a subsequent
    /// mode toggle on the retained revision does not silently dismiss the `selection-deferred`
    /// warning before the deferred revision (or a newer one) actually commits (Q27-02).
    private var suppressedDeferredRevision: PreviewFileRevision?
    private var suppressedDeferredBaselineRevision: PreviewFileRevision?
    /// Tracks a deferred revision whose `selection-deferred` notice the user explicitly dismissed
    /// so routine background polls do not immediately re-trigger the exact same dismissed revision
    /// while manual Reload or any newer revision on disk still loads immediately (Q26-15, Q27-02).
    private var dismissedDeferredRevision: PreviewFileRevision?
    /// R44 F-03: Tracks the highest preference revision whose render was deferred/cancelled while
    /// text remained selected so routine polls do not spin while selection stays active, yet any
    /// later preference update (even font-size-only) compares against committed DOM preferences.
    private var suppressedDeferredPreferenceRevision: UInt64?
    private var dismissedDeferredPreferenceRevision: UInt64?
    /// Tracks an automatic Follow tail render while off-main image analysis is still running so
    /// stopping Follow immediately cancels it and restores committed display state (Q27-03).
    private var activeFollowTailAnalysis: (renderVersion: Int, followSession: UUID)?
    private var lastSubmittedRenderingPreferences: WebRendererHost.RenderingPreferences?
    private var lastSubmittedRenderingDocGen: Int?
    private var lastSubmittedRenderingPreferenceRevision: UInt64 = 0
    private var lastCommittedRenderingPreferences: WebRendererHost.RenderingPreferences?
    private var lastCommittedRenderingDocGen: Int?
    private var lastCommittedRenderingPreferenceRevision: UInt64 = 0
    private var inFlightCapturedRenderingPreferences: WebRendererHost.RenderingPreferences?
    private var inFlightCapturedRenderingDocGen: Int?
    private var inFlightCapturedRenderingPreferenceRevision: UInt64 = 0
    private var lastReconciledNativePreferenceRevision: UInt64 = 0
    private var latestRefreshedPreferencesForDoc: (docGen: Int, revision: UInt64, prefs: [String: Any])?
    private var pendingPreferenceReRenderNeeded = false
    private var syntheticWebViewLoadedForTesting = false
    /// Tracks explicit user dismissal of a limit notice class (`.previewLimit` or `.previewLimitBeyondApp`)
    /// so subsequent reloads of the unchanged class respect dismissal while entering truncation or
    /// crossing to a different limit class presents fresh recovery and feedback (Q23-09).
    private var dismissedLimitIncidentKind: FailureKind?
    /// Monotonic read epoch incremented whenever a new document preparation starts or `applyWindow`
    /// accepts a new snapshot, preventing stale async size probes from overwriting newer sizes (Q23-08).
    private var previewReadEpoch: UInt64 = 0
    /// Monotonic version incremented on EVERY file-size observation (including rejected/unstable
    /// replacements) so in-flight `Open in FluxMarkdown` size probes never act on obsolete sizes (Q26-05).
    private var previewSizeObservationEpoch: UInt64 = 0
    private var committedShowCopyButtons = true
    private var activePrepareReadCancellation: ReadCancellationToken?
    private var activePrepareSlotToken: PhysicalReloadSlotTracker.SlotToken?
    private var activePrepareSlotTracker: PhysicalReloadSlotTracker?
    private var prepareReadTimeoutWorkItem: DispatchWorkItem?
    private var imageAnalysisTimeoutWorkItem: DispatchWorkItem?
    private var imageAnalysisOutcomeSettlement: ((QuickLookReloadOutcome) -> Void)?
    private var activeImageAnalysisCancelToken: ReadCancellationToken?
    private var activeImageAnalysisWaiterID: UUID?
    private var activeImageAnalysisSlotTracker: ImageAnalysisSlotTracker?
    /// Dedicated GCD queues for off-main image classification and blocking filesystem analysis
    /// so stalled network/external volumes never exhaust Swift Concurrency's CPU-core-width
    /// cooperative thread pool (bounded by `PhysicalImageAnalysisLimiter`).
    private static let imageAnalysisQueue = DispatchQueue(
        label: "com.xykong.MarkdownPreview.imageAnalysis",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let imageClassificationQueue = DispatchQueue(
        label: "com.xykong.MarkdownPreview.imageClassification",
        qos: .userInitiated,
        attributes: .concurrent
    )
    // Q31-04: Bound physical off-main image analysis workers globally and per document path so
    // repeated timeouts against a stalled volume cannot accumulate unbounded blocked workers,
    // while allowing healthy overlapping reloads (or retries right after an unblocked scan exits)
    // to acquire capacity cleanly without spurious ETIMEDOUT notices.
    internal final class PhysicalImageAnalysisLimiter: @unchecked Sendable {
        static let shared = PhysicalImageAnalysisLimiter()

        private struct ActiveSlot {
            let token: UUID
            let pathKey: String
            let isReserve: Bool
        }

        private struct Waiter {
            let id: UUID
            let pathKey: String
            let onAcquired: @Sendable (UUID) -> Void
            let onExhausted: (@Sendable () -> Void)?
        }

        enum AcquireResult {
            case acquired(UUID)
            case waiting(waiterID: UUID, hasTimedOutBlocker: Bool)
            case exhausted
        }

        private let lock = NSLock()
        private var activeSlots: [UUID: ActiveSlot] = [:]
        private var reserveSlot: ActiveSlot?
        private var reserveStalledCount = 0
        private let maxReserveStalled = 1
        private var stalledSlots: [UUID: ActiveSlot] = [:]
        private var activeByPath: [String: Int] = [:]
        private var stalledByPath: [String: Int] = [:]
        private var waiters: [Waiter] = []
        var maxGlobalOverrideForTesting: Int?
        var maxPerPathOverrideForTesting: Int?
        var maxStalledOverrideForTesting: Int?

        private func tryAcquireLocked(pathKey: String) -> UUID? {
            let maxGlobal = max(1, maxGlobalOverrideForTesting ?? 4)
            let maxPerPath = max(1, maxPerPathOverrideForTesting ?? 1)
            let maxStalled = max(maxGlobal, maxStalledOverrideForTesting ?? (maxGlobal * 4))
            let curPath = activeByPath[pathKey, default: 0] + stalledByPath[pathKey, default: 0]
            guard curPath < maxPerPath else { return nil }
            if activeSlots.count < maxGlobal && stalledSlots.count < maxStalled {
                let token = UUID()
                activeSlots[token] = ActiveSlot(token: token, pathKey: pathKey, isReserve: false)
                activeByPath[pathKey, default: 0] += 1
                return token
            }
            // R53 Q-07 & R54 Q-01: Keep one serialized healthy reserve lane open for unrelated
            // paths when the stalled quarantine is saturated, while capping timed-out reserve
            // workers at `maxReserveStalled = 1` so physical workers remain strictly bounded.
            if stalledSlots.count >= maxStalled && reserveSlot == nil && reserveStalledCount < maxReserveStalled {
                let token = UUID()
                reserveSlot = ActiveSlot(token: token, pathKey: pathKey, isReserve: true)
                activeByPath[pathKey, default: 0] += 1
                return token
            }
            return nil
        }

        private func drainWaitersLocked() -> [(UUID, @Sendable (UUID) -> Void)] {
            var granted: [(UUID, @Sendable (UUID) -> Void)] = []
            var idx = 0
            while idx < waiters.count {
                let w = waiters[idx]
                if let newToken = tryAcquireLocked(pathKey: w.pathKey) {
                    waiters.remove(at: idx)
                    granted.append((newToken, w.onAcquired))
                } else {
                    idx += 1
                }
            }
            return granted
        }

        private func isHardExhaustedLocked(maxStalled: Int) -> Bool {
            stalledSlots.count >= maxStalled
                && reserveStalledCount >= maxReserveStalled
                && activeSlots.isEmpty
                && reserveSlot == nil
        }

        var isAdmissionExhausted: Bool {
            lock.lock()
            defer { lock.unlock() }
            let maxGlobal = max(1, maxGlobalOverrideForTesting ?? 4)
            let maxStalled = max(maxGlobal, maxStalledOverrideForTesting ?? (maxGlobal * 4))
            return isHardExhaustedLocked(maxStalled: maxStalled)
        }

        func acquireOrWait(
            pathKey: String,
            onExhausted: (@Sendable () -> Void)? = nil,
            onAcquired: @escaping @Sendable (UUID) -> Void
        ) -> AcquireResult {
            lock.lock()
            defer { lock.unlock() }
            if let token = tryAcquireLocked(pathKey: pathKey) {
                return .acquired(token)
            }
            let maxGlobal = max(1, maxGlobalOverrideForTesting ?? 4)
            let maxStalled = max(maxGlobal, maxStalledOverrideForTesting ?? (maxGlobal * 4))
            if isHardExhaustedLocked(maxStalled: maxStalled) {
                return .exhausted
            }
            let hasTimedOutBlocker: Bool
            if stalledByPath[pathKey, default: 0] > 0 {
                hasTimedOutBlocker = true
            } else {
                hasTimedOutBlocker = !stalledSlots.isEmpty
            }
            let waiterID = UUID()
            waiters.append(Waiter(id: waiterID, pathKey: pathKey, onAcquired: onAcquired, onExhausted: onExhausted))
            return .waiting(waiterID: waiterID, hasTimedOutBlocker: hasTimedOutBlocker)
        }

        func markTimedOut(_ token: UUID) {
            var granted: [(UUID, @Sendable (UUID) -> Void)] = []
            var exhaustedCallbacks: [@Sendable () -> Void] = []
            lock.lock()
            var retiredSlot: ActiveSlot?
            if let slot = activeSlots.removeValue(forKey: token) {
                retiredSlot = slot
            } else if let r = reserveSlot, r.token == token {
                reserveSlot = nil
                reserveStalledCount += 1
                retiredSlot = r
            }
            if let slot = retiredSlot {
                let rem = activeByPath[slot.pathKey, default: 0] - 1
                if rem <= 0 {
                    activeByPath.removeValue(forKey: slot.pathKey)
                } else {
                    activeByPath[slot.pathKey] = rem
                }
                stalledSlots[token] = slot
                stalledByPath[slot.pathKey, default: 0] += 1
                granted = drainWaitersLocked()
                let maxGlobal = max(1, maxGlobalOverrideForTesting ?? 4)
                let maxStalled = max(maxGlobal, maxStalledOverrideForTesting ?? (maxGlobal * 4))
                if isHardExhaustedLocked(maxStalled: maxStalled) && !waiters.isEmpty {
                    exhaustedCallbacks = waiters.compactMap(\.onExhausted)
                    waiters.removeAll()
                }
            }
            lock.unlock()
            for (newToken, callback) in granted {
                callback(newToken)
            }
            for cb in exhaustedCallbacks {
                cb()
            }
        }

        func cancelWaiter(_ waiterID: UUID) {
            lock.lock()
            waiters.removeAll { $0.id == waiterID }
            lock.unlock()
        }

        func release(_ token: UUID) {
            var granted: [(UUID, @Sendable (UUID) -> Void)] = []
            lock.lock()
            if let slot = activeSlots.removeValue(forKey: token) {
                let rem = activeByPath[slot.pathKey, default: 0] - 1
                if rem <= 0 {
                    activeByPath.removeValue(forKey: slot.pathKey)
                } else {
                    activeByPath[slot.pathKey] = rem
                }
                granted = drainWaitersLocked()
            } else if let r = reserveSlot, r.token == token {
                reserveSlot = nil
                let rem = activeByPath[r.pathKey, default: 0] - 1
                if rem <= 0 {
                    activeByPath.removeValue(forKey: r.pathKey)
                } else {
                    activeByPath[r.pathKey] = rem
                }
                granted = drainWaitersLocked()
            } else if let slot = stalledSlots.removeValue(forKey: token) {
                if slot.isReserve {
                    reserveStalledCount = max(0, reserveStalledCount - 1)
                }
                let rem = stalledByPath[slot.pathKey, default: 0] - 1
                if rem <= 0 {
                    stalledByPath.removeValue(forKey: slot.pathKey)
                } else {
                    stalledByPath[slot.pathKey] = rem
                }
                granted = drainWaitersLocked()
            }
            lock.unlock()
            for (newToken, callback) in granted {
                callback(newToken)
            }
        }

        var activeCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return activeSlots.count + (reserveSlot != nil ? 1 : 0) + stalledSlots.count
        }

        var bucketCounts: (active: Int, stalled: Int, reserve: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (activeSlots.count, stalledSlots.count, reserveSlot != nil ? 1 : 0)
        }
    }

    private final class ImageAnalysisSlotTracker: @unchecked Sendable {
        enum WaitRegistration {
            case registered
            case alreadyGranted
            case cancelled
        }

        private let lock = NSLock()
        private var waiterID: UUID?
        private var grantedToken: UUID?
        private var cancelled = false

        func recordWaiting(_ id: UUID) -> WaitRegistration {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return .cancelled }
            if grantedToken != nil { return .alreadyGranted }
            waiterID = id
            return .registered
        }

        func isWaiting(_ id: UUID) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return !cancelled && grantedToken == nil && waiterID == id
        }

        func markGranted(_ token: UUID) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            waiterID = nil
            grantedToken = token
            return true
        }

        func cancelAndTakeState() -> (waiterID: UUID?, runningToken: UUID?) {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            let currentWaiter = waiterID
            let currentToken = grantedToken
            waiterID = nil
            grantedToken = nil
            return (currentWaiter, currentToken)
        }

        func timeOutAndTakeState() -> (waiterID: UUID?, runningToken: UUID?) {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            let currentWaiter = waiterID
            let currentToken = grantedToken
            waiterID = nil
            grantedToken = nil
            return (currentWaiter, currentToken)
        }
    }
    internal static var maxPhysicalImageAnalysesGlobalForTesting: Int? {
        get { PhysicalImageAnalysisLimiter.shared.maxGlobalOverrideForTesting }
        set { PhysicalImageAnalysisLimiter.shared.maxGlobalOverrideForTesting = newValue }
    }
    internal static var maxPhysicalImageAnalysesPerPathForTesting: Int? {
        get { PhysicalImageAnalysisLimiter.shared.maxPerPathOverrideForTesting }
        set { PhysicalImageAnalysisLimiter.shared.maxPerPathOverrideForTesting = newValue }
    }
    internal static var activePhysicalImageAnalysesCountForTesting: Int {
        PhysicalImageAnalysisLimiter.shared.activeCount
    }
    internal static var maxPhysicalImageAnalysesStalledForTesting: Int? {
        get { PhysicalImageAnalysisLimiter.shared.maxStalledOverrideForTesting }
        set { PhysicalImageAnalysisLimiter.shared.maxStalledOverrideForTesting = newValue }
    }
    internal static var imageAnalysisPoolCountsForTesting: (active: Int, stalled: Int, reserve: Int) {
        PhysicalImageAnalysisLimiter.shared.bucketCounts
    }
    internal var hasPendingDeferredImageIncidentForTesting: Bool { pendingDeferredImageIncident != nil }
    internal var imageAnalysisRunnerForTesting: ((URL, String, @escaping () -> Bool) -> MarkdownImageDataCollector.AnalysisResult)?
    private var activeReadingLimitRecheckToken: UInt64?
    private var readingLimitRecheckTokenCounter: UInt64 = 0
    private var activeReadingLimitRecheckKey: (docGen: Int, url: URL)?
    /// QS-09: Tracks which notice-owned open attempt (if any) owns the active reading open or
    /// preflight size check so dismissing that notice detaches only its own waiter without touching
    /// independent diagram-save waiters.
    private var readingOpenNoticeAttemptCounter: UInt64 = 0
    private var activeReadingLimitRecheckNoticeAttempt: UInt64?
    private var activeReadingOpenNoticeAttempt: UInt64?
    /// Q30-11: Coalesces active "Open in FluxMarkdown" reading launches by `(docGen, url)` and
    /// gives each accepted launch a monotonic intent token so superseded timeouts cannot attach
    /// an error notice after a successful launch.
    private var activeReadingOpenToken: UInt64 = 0
    private var activeReadingOpenKey: (docGen: Int, url: URL)?
    /// QS-11: Throttled independent preference refresh timestamp during routine/paused polls.
    private var lastAsyncPreferencePollUptime: TimeInterval = 0
    internal var preferencePollMinIntervalForTesting: TimeInterval?
    /// Coalesces physical `Open in FluxMarkdown` preflight size probes by `(docGen, pathKey)` and
    /// caps concurrent physical workers so retrying a stalled check attaches to the running call
    /// instead of starting additional blocked `stat`/`lstat` threads (Q27-09), while maintaining an
    /// independent deadline & completion per logical owner/request so concurrent open-document and
    /// diagram-save preflights never drop each other's callbacks (Q32-01).
    private final class ActivePhysicalReadingLimitProbe {
        private struct WaiterEntry {
            let ownerKey: String
            let token: UInt64
            let deadline: DispatchWorkItem
            let handler: (Result<UInt64, Error>, UInt64?) -> Void
        }
        let docGen: Int
        let pathKey: String
        let startReadEpoch: UInt64
        let startSizeEpoch: UInt64
        var isRetiredToStalled = false
        var isPhysicallyFinished = false
        var onAllWaitersRetired: (() -> Void)?
        private var waiters: [WaiterEntry] = []
        init(docGen: Int, pathKey: String, startReadEpoch: UInt64, startSizeEpoch: UInt64) {
            self.docGen = docGen
            self.pathKey = pathKey
            self.startReadEpoch = startReadEpoch
            self.startSizeEpoch = startSizeEpoch
        }
        func attachWaiter(
            ownerKey: String,
            token: UInt64,
            timeout: TimeInterval,
            handler: @escaping (Result<UInt64, Error>, UInt64?) -> Void
        ) {
            // Only replace an earlier waiter belonging to the exact same logical owner (e.g. a
            // manual retry of `open-reading`); distinct logical requests keep their own callbacks.
            for existing in waiters where existing.ownerKey == ownerKey {
                existing.deadline.cancel()
            }
            waiters.removeAll { $0.ownerKey == ownerKey }
            let work = DispatchWorkItem { [weak self] in
                guard let self, let idx = self.waiters.firstIndex(where: { $0.token == token }) else { return }
                let entry = self.waiters.remove(at: idx)
                if self.waiters.isEmpty {
                    self.onAllWaitersRetired?()
                }
                entry.handler(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))), nil)
            }
            waiters.append(WaiterEntry(ownerKey: ownerKey, token: token, deadline: work, handler: handler))
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeout), execute: work)
        }
        func deliver(_ result: Result<UInt64, Error>, preDeliverySizeEpoch: UInt64) {
            let pending = waiters
            waiters.removeAll()
            for entry in pending {
                entry.deadline.cancel()
                entry.handler(result, preDeliverySizeEpoch)
            }
        }
        func detachWaiter() {
            let pending = waiters
            waiters.removeAll()
            for entry in pending {
                entry.deadline.cancel()
            }
            onAllWaitersRetired?()
        }
        /// QS-09: Detaches ONLY the waiter matching `ownerKey` (and optional `token`), preserving
        /// concurrent independent waiters (e.g. diagram Save preflights) sharing the physical probe.
        func detachWaiter(ownerKey: String, token: UInt64? = nil) {
            for existing in waiters where existing.ownerKey == ownerKey && (token == nil || existing.token == token) {
                existing.deadline.cancel()
            }
            waiters.removeAll { $0.ownerKey == ownerKey && (token == nil || $0.token == token) }
            if waiters.isEmpty {
                onAllWaitersRetired?()
            }
        }
    }
    private let readingLimitProbeCapLock = NSLock()
    private var activePhysicalReadingLimitProbesTotal = 0
    private var stalledPhysicalReadingLimitProbesTotal = 0
    private var activePhysicalReadingLimitProbes: [ActivePhysicalReadingLimitProbe] = []
    internal var maxPhysicalReadingLimitProbesForTesting: Int?
    private let defaultMaxPhysicalReadingLimitProbes = 4
    internal var activePhysicalReadingLimitProbeCountForTesting: Int {
        readingLimitProbeCapLock.lock()
        defer { readingLimitProbeCapLock.unlock() }
        return activePhysicalReadingLimitProbesTotal + stalledPhysicalReadingLimitProbesTotal
    }
    private func tryAcquireReadingLimitProbeSlot(maxCap: Int) -> Bool {
        readingLimitProbeCapLock.lock()
        defer { readingLimitProbeCapLock.unlock() }
        guard activePhysicalReadingLimitProbesTotal < maxCap && stalledPhysicalReadingLimitProbesTotal < maxCap * 4 else {
            return false
        }
        activePhysicalReadingLimitProbesTotal += 1
        return true
    }
    private func retireReadingLimitProbeToStalled(_ probe: ActivePhysicalReadingLimitProbe) {
        readingLimitProbeCapLock.lock()
        if !probe.isRetiredToStalled && !probe.isPhysicallyFinished {
            probe.isRetiredToStalled = true
            activePhysicalReadingLimitProbesTotal = max(0, activePhysicalReadingLimitProbesTotal - 1)
            stalledPhysicalReadingLimitProbesTotal += 1
        }
        readingLimitProbeCapLock.unlock()
    }
    private func finishReadingLimitProbeSlot(_ probe: ActivePhysicalReadingLimitProbe) {
        readingLimitProbeCapLock.lock()
        if !probe.isPhysicallyFinished {
            probe.isPhysicallyFinished = true
            if probe.isRetiredToStalled {
                stalledPhysicalReadingLimitProbesTotal = max(0, stalledPhysicalReadingLimitProbesTotal - 1)
            } else {
                activePhysicalReadingLimitProbesTotal = max(0, activePhysicalReadingLimitProbesTotal - 1)
            }
        }
        readingLimitProbeCapLock.unlock()
    }
    private struct SearchLaunchCoalesceKey: Equatable {
        let docGen: Int
        let url: URL
        let placement: SearchWindowPlacement?
        let revision: PreviewFileRevision?
        let fileSize: UInt64
        let pausedFollow: Bool
    }
    private var activeSearchLaunchKey: SearchLaunchCoalesceKey?
    /// Tracks bounded physical search-size probes so bursts and retries after UI deadlines share
    /// an already-blocked physical `stat`/`lstat` for the same `(docGen, path, revision, readEpoch, sizeEpoch)`
    /// and cap concurrent physical workers even across revision changes (Q26-04, QS-07).
    private final class ActivePhysicalSearchSizeProbe {
        let docGen: Int
        let pathKey: String
        let revision: PreviewFileRevision?
        let startReadEpoch: UInt64
        let startSizeEpoch: UInt64
        var isRetiredToStalled = false
        var isPhysicallyFinished = false
        var onAllWaitersRetired: (() -> Void)?
        var waiterToken: UInt64?
        var waiterDeadline: DispatchWorkItem?
        var waiterHandler: ((Result<UInt64, Error>) -> Void)?
        init(docGen: Int, pathKey: String, revision: PreviewFileRevision?, startReadEpoch: UInt64, startSizeEpoch: UInt64) {
            self.docGen = docGen
            self.pathKey = pathKey
            self.revision = revision
            self.startReadEpoch = startReadEpoch
            self.startSizeEpoch = startSizeEpoch
        }
        func attachWaiter(token: UInt64, timeout: TimeInterval, handler: @escaping (Result<UInt64, Error>) -> Void) {
            waiterDeadline?.cancel()
            waiterToken = token
            waiterHandler = handler
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.waiterToken == token else { return }
                let cb = self.waiterHandler
                self.waiterToken = nil
                self.waiterDeadline = nil
                self.waiterHandler = nil
                self.onAllWaitersRetired?()
                cb?(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
            }
            waiterDeadline = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeout), execute: work)
        }
        func deliver(_ result: Result<UInt64, Error>) {
            waiterDeadline?.cancel()
            waiterDeadline = nil
            let cb = waiterHandler
            waiterToken = nil
            waiterHandler = nil
            cb?(result)
        }
        func detachWaiter() {
            waiterDeadline?.cancel()
            waiterDeadline = nil
            waiterToken = nil
            waiterHandler = nil
            onAllWaitersRetired?()
        }
    }
    private let searchSizeProbeCapLock = NSLock()
    private var activePhysicalSearchSizeProbesTotal = 0
    private var stalledPhysicalSearchSizeProbesTotal = 0
    private var activePhysicalSearchSizeProbes: [ActivePhysicalSearchSizeProbe] = []
    internal var maxPhysicalSearchSizeProbesForTesting: Int?
    private let defaultMaxPhysicalSearchSizeProbes = 2
    /// Monotonic deadline and retry counter bound to one original Find request across epoch changes (QS-05).
    private var activeSearchRequestDeadlineUptime: TimeInterval?
    private var activeSearchSizeRecheckAttempts: Int = 0
    internal var maxSearchSizeRecheckAttemptsForTesting: Int?
    private let defaultMaxSearchSizeRecheckAttempts = 3
    internal var activePhysicalSearchSizeProbeCountForTesting: Int {
        searchSizeProbeCapLock.lock()
        defer { searchSizeProbeCapLock.unlock() }
        return activePhysicalSearchSizeProbesTotal + stalledPhysicalSearchSizeProbesTotal
    }
    private func tryAcquireSearchSizeProbeSlot(maxProbes: Int) -> Bool {
        searchSizeProbeCapLock.lock()
        defer { searchSizeProbeCapLock.unlock() }
        guard activePhysicalSearchSizeProbesTotal < maxProbes && stalledPhysicalSearchSizeProbesTotal < maxProbes * 4 else {
            return false
        }
        activePhysicalSearchSizeProbesTotal += 1
        return true
    }
    private func retireSearchSizeProbeToStalled(_ probe: ActivePhysicalSearchSizeProbe) {
        searchSizeProbeCapLock.lock()
        if !probe.isRetiredToStalled && !probe.isPhysicallyFinished {
            probe.isRetiredToStalled = true
            activePhysicalSearchSizeProbesTotal = max(0, activePhysicalSearchSizeProbesTotal - 1)
            stalledPhysicalSearchSizeProbesTotal += 1
        }
        searchSizeProbeCapLock.unlock()
    }
    private func finishSearchSizeProbeSlot(_ probe: ActivePhysicalSearchSizeProbe) {
        searchSizeProbeCapLock.lock()
        if !probe.isPhysicallyFinished {
            probe.isPhysicallyFinished = true
            if probe.isRetiredToStalled {
                stalledPhysicalSearchSizeProbesTotal = max(0, stalledPhysicalSearchSizeProbesTotal - 1)
            } else {
                activePhysicalSearchSizeProbesTotal = max(0, activePhysicalSearchSizeProbesTotal - 1)
            }
        }
        searchSizeProbeCapLock.unlock()
    }
    private var currentDocumentCanonicalPath: String?
    /// R41 F-09: Canonical path matching the currently committed WebView DOM identity.
    private var committedDocumentCanonicalPath: String?
    /// R41 F-09: Pending retargeted canonical path awaiting a replacement render commit.
    private var pendingRenderCanonicalPath: String?
    /// R43 F-05: Read-bound canonical base directory accompanying `currentDocumentCanonicalPath`
    /// so image resolution uses the exact directory bound at file-read time.
    private var currentDocumentCanonicalBaseDirectory: URL?
    private var committedDocumentCanonicalBaseDirectory: URL?
    private var pendingRenderCanonicalBaseDirectory: URL?
    private var currentNoticeDocumentToken: UUID?
    private var hasCommittedUsableRenderForCurrentDocument = false
    /// Tracks whether the current document/revision still awaits its initial render submission so
    /// a failed initial render or timed-out image scan does not loop every 2s poll while preserving
    /// early Follow head fallback and unstable-prepare rereads (Q17-02).
    private var needsInitialRenderForCurrentDocument = false
    /// Token of the most recently presented search-related toast so delayed Find success dismisses
    /// ONLY its own search toast and never removes an unrelated newer toast (Q17-18).
    private var activeSearchToastToken: UInt64?
    private var lastReloadFailureOriginatedFromTail = false
    private var hasUnresolvedReloadContentFailure = false
    private var failedContentRevision: PreviewFileRevision?
    private var failedContentOriginatedFromTail = false
    private var reloadContentRecoveryRetryRemaining = 0
    private var consecutiveReloadTimeouts = 0
    /// R44 F-08: Monotonic uptime deadline for automatic reload backoff so wall-clock adjustments
    /// backward can never suspend active Follow updates for hours.
    private var reloadStallBackoffUntilUptime: TimeInterval?
    /// Injectable monotonic elapsed clock (`systemUptime`) for deterministic backoff tests (R44 F-08).
    internal var monotonicTimeProviderForTesting: (() -> TimeInterval)?
    private func currentMonotonicUptime() -> TimeInterval {
        monotonicTimeProviderForTesting?() ?? ProcessInfo.processInfo.systemUptime
    }
    /// R41 F-08, R42 F-04, R42 F-08: Bind coalesced reloads and slot waiters to their owning
    /// document, Follow session, and unstable-resample attempt so cancelled/suspended Follow
    /// sessions cannot restart disk updates and slot contention never resets resample counts.
    private struct QueuedPhysicalReloadIntent {
        let docGen: Int
        let url: URL
        let pathKey: String
        let force: Bool
        let isAutomaticRecoveryRetry: Bool
        let unstableResampleAttempt: Int
        let following: Bool
        let followSession: UUID?
    }
    private var coalescedReloadPendingForPath: QueuedPhysicalReloadIntent?
    /// Tracks physical reload reads detached by this controller (e.g. `stopFollowing()`) and any
    /// bounded, cancellable waiter for a busy physical slot so a brief prior read on the same path
    /// or global pool does not immediately fail a fresh Follow or Reload request (Q20-03, Q21-03).
    private var retiringPhysicalReadPathKeys: [ObjectIdentifier: String] = [:]
    private var retiringPhysicalReadWaitTimeoutWorkItem: DispatchWorkItem?
    private var pendingRetiringPhysicalReadCompletions: [(QuickLookReloadOutcome) -> Void] = []
    private var pendingPhysicalSlotWaiterID: UUID?
    private var pendingPhysicalSlotWaitTracker: PhysicalReloadSlotTracker?
    private var pendingPhysicalSlotWaitIntent: QueuedPhysicalReloadIntent?
    /// Captures an image-read incident that occurred while a higher-priority notice was mounted so
    /// dismissing the transient notice immediately reveals working image recovery and reporting (Q21-06).
    private var pendingDeferredImageIncident: (docGen: Int, imageGen: Int, incident: ErrorIncident)?
    /// Distinguishes status-probe suspension from an explicit Stop Following so the displayed tail
    /// and its `follow-status` recovery notice survive routine disabled-mode polling until explicit
    /// user recovery, dismissal, or document change (Q20-04).
    private var followSuspendedByStatusProbeFailure = false
    /// Set when the user explicitly requests Follow restart or manual Reload so the `follow-status`
    /// notice is cleared only once that explicit recovery render commits (Q20-04).
    private var pendingFollowStatusNoticeResolution = false
    private struct SuppressedReloadFailureSignature: Equatable {
        let documentGeneration: Int
        let fromTail: Bool
        let revision: PreviewFileRevision?
        let errorDomain: String
        let errorCode: Int
    }
    private var lastPresentedReloadFailureSignature: SuppressedReloadFailureSignature?
    private var suppressedAutoReloadFailureSignature: SuppressedReloadFailureSignature?
    private var activeSearchSizeRecheckToken: UInt64?
    internal var searchSizeRecheckForTesting: ((URL) throws -> UInt64)?
    private var unstableSearchRecheckAttempts = 0
    private let maxUnstableSearchRechecks = 3
    private let legacyScrollSaveGate = LegacyScrollSaveGate()
    private var searchLaunchToken: UInt64 = 0
    private var activeSearchLaunchToken: UInt64?
    /// Exposes active copy bridge generation for S2-05 synchronization tests.
    internal var currentCopyGenerationForTesting: String { activeCopyGeneration.isEmpty ? errorRegistry.scope.uuidString : activeCopyGeneration }
    /// Directly processes a synthetic `domCommitted` bridge payload in unit tests (S2-05, Q7-05, Q7-15).
    internal func handleDOMCommittedForTesting(generation: String, renderVersion: Int? = nil) {
        commitDOMGeneration(generation, renderVersion: renderVersion)
    }
    /// Directly processes a synthetic `errorFeedback` bridge payload in unit tests (S2-05).
    internal func receiveErrorFeedbackForTesting(_ body: [String: Any]) -> Bool {
        errorRegistry.receive(body) != nil
    }

    private func commitDOMGeneration(_ generation: String, renderVersion incomingRenderVersion: Int? = nil) {
        // Q29-04: Reject a delayed `domCommitted` message whose renderVersion belongs to an older
        // submission reusing the same feedback generation, so an earlier reload can never promote
        // the newer reload's staged snapshot or image resources before the newer render commits.
        if let incomingRenderVersion {
            if let staged = stagedCommittedSnapshot, staged.renderVersion != incomingRenderVersion {
                return
            }
            if let activeOwner = activeRenderOwner, activeOwner.renderVersion != incomingRenderVersion {
                return
            }
        }
        // Q27-03: Refuse late DOM commit acknowledgements for an automatic Follow tail render
        // after Follow has been stopped or switched to a newer session.
        if let staged = stagedCommittedSnapshot,
           staged.generation == generation,
           staged.isAutomaticFollowTail,
           (!followState.enabled || followState.session != staged.followSession) {
            discardStagedCandidate(generation: generation, renderVersion: staged.renderVersion)
            return
        }
        let promoted = errorRegistry.commitStagedDocument(generation: generation)
        if promoted || errorRegistry.scope.uuidString == generation {
            activeCopyGeneration = generation
            if let staged = stagedCommittedSnapshot, staged.generation == generation,
               (incomingRenderVersion == nil || staged.renderVersion == incomingRenderVersion) {
                let previousDisplayedTruncated = displayedPreviewIsTruncated
                let previousDisplayedLimitKind = PreviewLimitNotice.failureKind(fileSize: displayedPreviewFileSize)
                let nextLimitKind = PreviewLimitNotice.failureKind(fileSize: staged.fileSize)
                let enteredTruncation = staged.isTruncated && !previousDisplayedTruncated
                let changedLimitClass = staged.isTruncated && previousDisplayedTruncated && (nextLimitKind != previousDisplayedLimitKind)
                if !staged.isTruncated || enteredTruncation || changedLimitClass {
                    dismissedLimitIncidentKind = nil
                }
                let shouldPresentLimitIncident = staged.isTruncated
                    && (enteredTruncation || changedLimitClass)
                    && dismissedLimitIncidentKind != nextLimitKind

                let previousCommittedRevision = lastCommittedPreviewRevision
                lastCommittedPreviewContent = staged.content
                lastCommittedWindowStartByte = staged.windowStartByte
                lastCommittedWindowOmitsLeadingContent = staged.windowOmitsLeadingContent
                lastCommittedPreviewRevision = staged.revision ?? lastCommittedPreviewRevision
                lastCommittedTailSnapshot = staged.tailSnapshot
                lastCommittedRenderingPreferences = staged.renderingPreferences
                lastCommittedRenderingDocGen = documentGeneration
                lastCommittedRenderingPreferenceRevision = max(
                    lastCommittedRenderingPreferenceRevision,
                    staged.renderingPreferenceRevision
                )
                if let supPrefRev = suppressedDeferredPreferenceRevision,
                   staged.renderingPreferenceRevision >= supPrefRev {
                    suppressedDeferredPreferenceRevision = nil
                    dismissedDeferredPreferenceRevision = nil
                } else if let disPrefRev = dismissedDeferredPreferenceRevision,
                          staged.renderingPreferenceRevision >= disPrefRev {
                    dismissedDeferredPreferenceRevision = nil
                }
                if let committedPath = staged.canonicalPath {
                    committedDocumentCanonicalPath = committedPath
                    currentDocumentCanonicalPath = committedPath
                    if pendingRenderCanonicalPath == committedPath {
                        pendingRenderCanonicalPath = nil
                    }
                }
                if let committedBase = staged.canonicalBaseDirectory {
                    committedDocumentCanonicalBaseDirectory = committedBase
                    currentDocumentCanonicalBaseDirectory = committedBase
                    if pendingRenderCanonicalBaseDirectory == committedBase {
                        pendingRenderCanonicalBaseDirectory = nil
                    }
                }
                // Q27-02: Clear a suppressed `selection-deferred` revision ONLY once the deferred
                // revision (or a newer one) actually commits, never when a mode switch re-renders
                // the retained baseline revision.
                if suppressedDeferredRevision != nil,
                   let committedRev = staged.revision,
                   committedRev != suppressedDeferredBaselineRevision {
                    suppressedDeferredRevision = nil
                    suppressedDeferredBaselineRevision = nil
                    dismissedDeferredRevision = nil
                } else if let committedRev = staged.revision,
                          let dismissedRev = dismissedDeferredRevision,
                          committedRev == dismissedRev || committedRev != previousCommittedRevision {
                    dismissedDeferredRevision = nil
                }
                committedShowCopyButtons = staged.showCopyButtons
                displayedPreviewIsTruncated = staged.isTruncated
                displayedWindowStartByte = staged.windowStartByte
                displayedWindowOmitsLeadingContent = staged.windowOmitsLeadingContent
                displayedWindowEndByte = staged.windowEndByte
                displayedWindowStartLine = staged.windowStartLine
                displayedWindowStartLineUnknown = staged.windowStartLineUnknown
                displayedPreviewFileSize = staged.fileSize
                displayedReadLimit = staged.readLimit
                displayedHasIncompleteTrailingSequence = staged.hasIncompleteTrailingSequence
                if staged.isSameScopeAppend {
                    _ = errorRegistry.commitSameScopeContext(forGeneration: generation, renderVersion: staged.renderVersion)
                }
                if staged.retiresImageResources {
                    // Q27-11: A clean Source View commit retires the previous preview's image
                    // generation, invalidating late image read failures and hiding stale warnings.
                    localSchemeHandler?.invalidateResources()
                    activeImageResourceGeneration = 0
                    failedImageResourceGeneration = nil
                    incompleteImageAnalysisGeneration = nil
                    pendingStagedFailedImageResourceGeneration = nil
                    dismissedImageFailureGeneration = nil
                    unreadableImageCause = nil
                    pendingDeferredImageIncident = nil
                    removeImageNotices()
                } else if let stagedImgGen = staged.imageResourceGeneration {
                    _ = localSchemeHandler?.commitStagedResources(generation: stagedImgGen)
                    activeImageResourceGeneration = stagedImgGen
                    dismissedImageFailureGeneration = nil
                    unreadableImageCause = staged.unreadableImageCause
                    // Q29-05 & Q31-07: Replay any image scheme failure latched on this staged generation
                    // before DOM commit, or clear previous generation's image failure & queued deferred
                    // notice ONLY now that the replacement generation has actually committed.
                    if pendingStagedFailedImageResourceGeneration == stagedImgGen {
                        pendingStagedFailedImageResourceGeneration = nil
                        failedImageResourceGeneration = stagedImgGen
                    } else {
                        pendingStagedFailedImageResourceGeneration = nil
                        if failedImageResourceGeneration != stagedImgGen {
                            failedImageResourceGeneration = nil
                        }
                        if pendingDeferredImageIncident?.imageGen != stagedImgGen {
                            pendingDeferredImageIncident = nil
                        }
                    }
                }
                let promotedPreCommitImageFailure = (staged.imageResourceGeneration != nil
                    && failedImageResourceGeneration == staged.imageResourceGeneration
                    && staged.imageResourceGeneration != 0)
                stagedCommittedSnapshot = nil
                if changedLimitClass {
                    for notice in view.subviews.compactMap({ $0 as? IncidentNotice })
                        where !notice.isFallbackOverlay
                            && notice.noticeGroupKey != "diagram-export"
                            && notice.incidentForTesting.stage != "export-diagram"
                            && notice.failureKind == previousDisplayedLimitKind {
                        notice.removeFromSuperview()
                    }
                }
                updateTruncationNotice(displayedPreviewIsTruncated, presentIncident: shouldPresentLimitIncident)
                if promotedPreCommitImageFailure && showsImageWarning {
                    showFailure(.images, forGeneration: generation)
                }
                if !displayedPreviewIsTruncated {
                    for notice in view.subviews.compactMap({ $0 as? IncidentNotice })
                        where !notice.isFallbackOverlay
                            && notice.noticeGroupKey != "diagram-export"
                            && notice.incidentForTesting.stage != "export-diagram"
                            && [.previewLimit, .previewLimitBeyondApp].contains(notice.failureKind) {
                        notice.removeFromSuperview()
                    }
                }
            }
            if promoted {
                diagramExportBridge.retireNotices(forScopeChangedTo: generation)
            }
        }
    }

    private func discardStagedCandidate(generation: String, renderVersion: Int? = nil) {
        errorRegistry.discardStagedDocument(generation: generation)
        errorRegistry.discardSameScopeContext(forRenderVersion: renderVersion)
        if let staged = stagedCommittedSnapshot,
           staged.generation == generation,
           renderVersion == nil || staged.renderVersion == renderVersion {
            if let stagedImgGen = staged.imageResourceGeneration {
                localSchemeHandler?.discardStagedResources(generation: stagedImgGen)
                if pendingStagedFailedImageResourceGeneration == stagedImgGen {
                    pendingStagedFailedImageResourceGeneration = nil
                }
            }
            stagedCommittedSnapshot = nil
        }
    }

    private func cancelPendingPrepareSlotWait() {
        if let waiterID = pendingPrepareSlotWaiterID {
            pendingPrepareSlotWaitTracker?.removeCapacityWaiter(id: waiterID)
        }
        pendingPrepareSlotWaiterID = nil
        pendingPrepareSlotWaitTracker = nil
    }

    private var committedShowsTailWindow: Bool { lastCommittedWindowOmitsLeadingContent }

    private func cancelImageAnalysisTimeout(settlementOutcome: QuickLookReloadOutcome? = .cancelled) {
        imageAnalysisTimeoutWorkItem?.cancel()
        imageAnalysisTimeoutWorkItem = nil
        if let waiterID = activeImageAnalysisWaiterID {
            activeImageAnalysisWaiterID = nil
            PhysicalImageAnalysisLimiter.shared.cancelWaiter(waiterID)
        }
        if let tracker = activeImageAnalysisSlotTracker {
            activeImageAnalysisSlotTracker = nil
            let (trackedWaiterID, runningToken) = tracker.cancelAndTakeState()
            if let trackedWaiterID {
                PhysicalImageAnalysisLimiter.shared.cancelWaiter(trackedWaiterID)
            }
            // R52 Q-03: Transfer any superseded in-flight physical slot to timed-out state so
            // repeated document switches over a hung volume never hide stalled blockers from
            // subsequent healthy documents while physical release remains owned by worker defer.
            if let runningToken {
                PhysicalImageAnalysisLimiter.shared.markTimedOut(runningToken)
            }
        }
        activeImageAnalysisCancelToken?.cancel()
        activeImageAnalysisCancelToken = nil
        let settle = imageAnalysisOutcomeSettlement
        imageAnalysisOutcomeSettlement = nil
        if let settlementOutcome {
            settle?(settlementOutcome)
        }
    }

    private func cancelPrepareReadTimeout() {
        prepareReadTimeoutWorkItem?.cancel()
        prepareReadTimeoutWorkItem = nil
    }

    private func cancelRenderTimeout() {
        cancelImageAnalysisTimeout()
        activeRenderOwner?.retire()
        activeRenderOwner = nil
    }

    private static func contentBytesEqual(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (a?, b?): return a.utf8.elementsEqual(b.utf8)
        default: return false
        }
    }
    /// Extension-only session theme override kept out of the read-only shared store so it never masks
    /// future host preference writes on reuse (S2-20).
    private var sessionThemeOverride: AppearanceMode? = nil
    private var effectiveAppearanceMode: AppearanceMode {
        sessionThemeOverride ?? appearancePreferences.currentMode
    }
    private let prepareVersion = RenderVersionCounter()

    private func cancelPendingUnstableResample() {
        pendingUnstableResampleToken &+= 1
        pendingUnstableResampleWorkItem?.cancel()
        pendingUnstableResampleWorkItem = nil
        let pendingCompletion = pendingUnstableResampleCompletion
        pendingUnstableResampleCompletion = nil
        pendingCompletion?(.cancelled)
    }

    private func cancelActiveRead(queuedForcedReloadOutcome: QuickLookReloadOutcome = .cancelled) {
        cancelPendingUnstableResample()
        cancelPrepareReadTimeout()
        cancelPendingPrepareSlotWait()
        // R58 Q-01: Atomically retire any in-flight physical prepare or reload read slot into
        // stalled quarantine on cancellation so switching away from stalled mounts before their
        // logical timeout never leaks active admission capacity.
        if let prepToken = activePrepareSlotToken, let prepTracker = activePrepareSlotTracker {
            activePrepareSlotToken = nil
            activePrepareSlotTracker = nil
            prepTracker.markTimedOut(prepToken)
        }
        activePrepareReadCancellation?.cancel()
        activePrepareReadCancellation = nil
        let previousReloadOwner = activeReloadReadOwner
        activeReloadReadOwner = nil
        if let reloadToken = previousReloadOwner?.physicalSlotToken,
           let reloadTracker = previousReloadOwner?.physicalSlotTracker {
            reloadTracker.markTimedOut(reloadToken)
        }
        previousReloadOwner?.cancellation.cancel()
        fileReadVersion.next()
        let queued = previousReloadOwner?.takeQueuedForcedReload()
        // Settle the retired reload owner once on cancellation so callers never hang waiting on a
        // stalled background read and late completions remain no-ops (Q13-14, R43 F-04).
        previousReloadOwner?.settle(.cancelled)
        if let completions = queued?.completions {
            for cb in completions { cb(queuedForcedReloadOutcome) }
        }
    }

    private func finishPendingPrepare(_ error: Error?, forVersion version: Int? = nil) {
        if let version, pendingPrepare?.version != version { return }
        initialPreparationInFlight = false
        guard let pending = pendingPrepare else { return }
        pendingPrepare = nil
        pending.handler(error)
    }

    private func finishPendingManualReloads(
        outcome: QuickLookReloadOutcome,
        extraCompletions: [(QuickLookReloadOutcome) -> Void] = []
    ) {
        let afterPrepare = pendingReloadCompletionsAfterPrepare
        pendingReloadCompletionsAfterPrepare.removeAll()
        let afterHandshake = pendingHandshakeReloadCompletions
        pendingHandshakeReloadCompletions.removeAll()
        let coalesced = activeReloadReadOwner?.takeQueuedForcedReload().completions ?? []
        for cb in afterPrepare { cb(outcome) }
        for cb in afterHandshake { cb(outcome) }
        for cb in coalesced { cb(outcome) }
        for cb in extraCompletions { cb(outcome) }
    }

    private func removeAllIncidentNotices(preserveRendererResources: Bool = false) {
        pendingDeferredImageIncident = nil
        for notice in view.subviews.compactMap({ $0 as? IncidentNotice }) {
            if preserveRendererResources && notice.failureKind == .rendererResources { continue }
            notice.removeFromSuperview()
        }
        if let webView {
            for notice in webView.subviews.compactMap({ $0 as? IncidentNotice }) {
                notice.removeFromSuperview()
            }
        }
    }

    /// Handoff and preflight notice stages that represent independent user-initiated actions
    /// (Finder reveal/copy, opening in host app, or preflight size checks) and must NOT be cleared
    /// by ordinary preview reads or renders until their own operation succeeds or is dismissed (Q29-11, Q31-06).
    private static let preservedHandoffNoticeStages: Set<String> = [
        "reveal-finder",
        "finder-copy-path",
        "open-document",
        "preflight-size",
        "export-diagram",
    ]

    private func removeResolvedRenderNotices() {
        let resolvedKinds: Set<FailureKind> = [.fileRead, .renderer, .source]
        let clearFollowStatus = pendingFollowStatusNoticeResolution || followState.enabled
        if clearFollowStatus {
            pendingFollowStatusNoticeResolution = false
        }
        let preserveSelectionDeferred = (suppressedDeferredRevision != nil || suppressedDeferredPreferenceRevision != nil)
        // Keep active feedback fallback overlays, unresolved `follow-status` notices,
        // unresolved `selection-deferred` notices, and unresolved handoff/Finder notices
        // intact across ordinary/mode-switch renders until explicitly resolved or dismissed (Q10-04, Q20-04, Q27-02, Q29-11, Q31-06).
        for notice in view.subviews.compactMap({ $0 as? IncidentNotice })
            where !notice.isFallbackOverlay
                && resolvedKinds.contains(notice.failureKind)
                && !Self.preservedHandoffNoticeStages.contains(notice.incidentForTesting.stage ?? "")
                && (clearFollowStatus || notice.incidentForTesting.stage != "follow-status")
                && (!preserveSelectionDeferred || notice.incidentForTesting.stage != "selection-deferred") {
            notice.removeFromSuperview()
        }
    }

    private func removeOpenDocumentHandoffNotices() {
        // Q33-06: Restrict reading-handoff cleanup strictly to `.fileRead` handoff/preflight notices
        // so a successful reading retry never strips an unrelated `.diagramExport` Copy PNG notice.
        for notice in view.subviews.compactMap({ $0 as? IncidentNotice })
            where !notice.isFallbackOverlay
                && notice.failureKind == .fileRead
                && (notice.incidentForTesting.stage == "open-document" || notice.incidentForTesting.stage == "preflight-size") {
            notice.removeFromSuperview()
        }
    }

    private func removeFollowStatusNotices() {
        for notice in view.subviews.compactMap({ $0 as? IncidentNotice })
            where !notice.isFallbackOverlay && notice.incidentForTesting.stage == "follow-status" {
            notice.removeFromSuperview()
        }
    }

    /// Detaches the active retiring physical-read slot waiter and returns its queued completions
    /// without invoking them yet, so timeout handling can run `handleRefreshFailure` (which stops
    /// Follow) before settling those completions with `.failed` instead of `.cancelled` (Q29-09).
    private func detachRetiringPhysicalReadWaiter() -> [(QuickLookReloadOutcome) -> Void] {
        retiringPhysicalReadWaitTimeoutWorkItem?.cancel()
        retiringPhysicalReadWaitTimeoutWorkItem = nil
        if let waiterID = pendingPhysicalSlotWaiterID {
            pendingPhysicalSlotWaitTracker?.removeCapacityWaiter(id: waiterID)
        }
        if let intent = pendingPhysicalSlotWaitIntent,
           let pending = coalescedReloadPendingForPath,
           pending.pathKey == intent.pathKey,
           pending.docGen == intent.docGen,
           pending.following == intent.following,
           (!intent.following || pending.followSession == intent.followSession) {
            coalescedReloadPendingForPath = nil
        }
        pendingPhysicalSlotWaiterID = nil
        pendingPhysicalSlotWaitTracker = nil
        pendingPhysicalSlotWaitIntent = nil
        let callbacks = pendingRetiringPhysicalReadCompletions
        pendingRetiringPhysicalReadCompletions.removeAll()
        return callbacks
    }

    /// True whenever routine disk polling is paused or suspended (paused/waiting Follow OR
    /// status-probe suspension), so `.stable` size observations may be stale and handoffs must
    /// revalidate live size on disk before rejecting or launching the host app (Q28-04, Q34-04, R42 F-10).
    private var requiresLiveSizeRecheckForHandoff: Bool {
        (followState.enabled && (followState.paused || followState.linesWaiting))
            || followSuspendedByStatusProbeFailure
    }

    /// Resolves `rejectSymlink` off-main when initial prepare timed out or was cancelled before
    /// `currentURLOriginallySymlink` was sampled, while preserving `rejectSymlink = true` once a
    /// document has been confirmed as a regular file (Q13-16, R42 F-03).
    private func resolveRejectSymlinkOffMain(
        knownOriginallySymlink: Bool?,
        url: URL,
        capturedDocGen: Int,
        metadataLookup: ((URL) -> (isSymlink: Bool, canonicalPath: String))?
    ) -> Bool {
        if let knownOriginallySymlink {
            return !knownOriginallySymlink
        }
        let sampledIsSymlink = metadataLookup?(url).isSymlink ?? PreviewFileReader.isSymbolicLink(at: url)
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.documentGeneration == capturedDocGen,
                  self.currentURL == url,
                  self.currentURLOriginallySymlink == nil else { return }
            self.currentURLOriginallySymlink = sampledIsSymlink
        }
        return !sampledIsSymlink
    }

    private func cancelRetiringPhysicalReadWait(outcome: QuickLookReloadOutcome) {
        let callbacks = detachRetiringPhysicalReadWaiter()
        for cb in callbacks { cb(outcome) }
    }

    private func removeImageNotices() {
        pendingDeferredImageIncident = nil
        for notice in view.subviews.compactMap({ $0 as? IncidentNotice }) where !notice.isFallbackOverlay && notice.failureKind == .images {
            notice.removeFromSuperview()
        }
    }

    @objc private func incidentNoticeVisibilityDidChange(_ notification: Notification) {
        guard isViewLoaded, (notification.object as AnyObject?) === view else { return }
        presentDeferredImageIncidentIfEligible()
    }

    private func presentDeferredImageIncidentIfEligible() {
        guard let pending = pendingDeferredImageIncident else { return }
        guard pending.docGen == documentGeneration,
              pending.imageGen == activeImageResourceGeneration,
              activeImageResourceGeneration > 0,
              showsImageWarning,
              dismissedImageFailureGeneration != activeImageResourceGeneration else {
            if pending.docGen != documentGeneration || pending.imageGen != activeImageResourceGeneration || !previewHasUnreadableImages {
                pendingDeferredImageIncident = nil
            }
            return
        }
        guard !hasHigherPriorityNotice(than: .images) else { return }
        pendingDeferredImageIncident = nil
        if view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .images && $0.incidentScope == errorRegistry.scope }) {
            return
        }
        attachFailureNotice(kind: .images, incident: pending.incident, capturedResourceGen: pending.imageGen)
    }

    private func removeSearchFailureNotices() {
        for notice in view.subviews.compactMap({ $0 as? IncidentNotice }) where !notice.isFallbackOverlay && notice.failureKind == .search {
            notice.removeFromSuperview()
        }
    }

    private func hasHigherPriorityNotice(than kind: FailureKind) -> Bool {
        guard kind == .images else { return false }
        return view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind != .images }
    }

    private func logDiagnosticStage(_ stage: QuickLookDiagnosticStage, error: Error? = nil) {
        guard let url = currentURL, let token = QuickLookProbeEvidence.token(for: url) else { return }
        let bundle = Bundle(for: type(of: self))
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let marker = QuickLookProbeEvidence.diagnosticMarker(token: token, version: version, build: build, stage: stage, attempt: diagnosticAttempt, context: currentPreviewMode == .compact ? .compact : .quicklook, error: error) else { return }
        os_log("%{public}@", log: logger, type: .default, marker)
    }

    private func showFailure(
        _ kind: FailureKind,
        phase: IncidentPhase = .failed,
        error: Error? = nil,
        stage: String? = nil,
        guidance: String? = nil,
        forGeneration generation: String? = nil,
        settingsOverrides: [String: Any]? = nil,
        isBeyondAppLimitOverride: Bool? = nil
    ) {
        if kind == .images {
            if dismissedImageFailureGeneration == activeImageResourceGeneration && activeImageResourceGeneration > 0 { return }
            if view.subviews.compactMap({ $0 as? IncidentNotice }).contains(where: { $0.failureKind == .images && $0.incidentScope == errorRegistry.scope }) {
                return
            }
            if hasHigherPriorityNotice(than: .images) {
                // Capture the image incident immediately and queue it behind the active transient
                // notice so dismissing that notice reveals working image recovery & reporting (Q21-06).
                if pendingDeferredImageIncident?.docGen == documentGeneration
                    && pendingDeferredImageIncident?.imageGen == activeImageResourceGeneration {
                    return
                }
                let capturedIncident = errorRegistry.nativeFailure(
                    .images,
                    phase: phase,
                    error: error,
                    stage: stage,
                    forGeneration: generation,
                    settingsOverrides: settingsOverrides
                )
                pendingDeferredImageIncident = (
                    docGen: documentGeneration,
                    imageGen: activeImageResourceGeneration,
                    incident: capturedIncident
                )
                return
            }
        }
        if kind == .renderer || kind == .rendererResources { logDiagnosticStage(.rendererFailed, error: error) }
        let incident = errorRegistry.nativeFailure(
            kind,
            phase: phase,
            error: error,
            stage: stage,
            forGeneration: generation,
            settingsOverrides: settingsOverrides
        )
        attachFailureNotice(
            kind: kind,
            incident: incident,
            guidanceOverride: guidance,
            capturedResourceGen: activeImageResourceGeneration,
            isBeyondAppLimitOverride: isBeyondAppLimitOverride
        )
    }

    private func attachFailureNotice(
        kind: FailureKind,
        incident: ErrorIncident,
        guidanceOverride: String? = nil,
        capturedResourceGen: Int,
        isBeyondAppLimitOverride: Bool? = nil
    ) {
        let onDismiss: (() -> Void)?
        if kind == .images {
            pendingDeferredImageIncident = nil
            onDismiss = { [weak self] in
                guard let self else { return }
                if self.activeImageResourceGeneration == capturedResourceGen {
                    self.dismissedImageFailureGeneration = capturedResourceGen
                }
            }
        } else if kind == .reload {
            let capturedSig = lastPresentedReloadFailureSignature
            onDismiss = { [weak self] in
                guard let self else { return }
                self.suppressedAutoReloadFailureSignature = capturedSig
                self.lastReloadFailureOriginatedFromTail = false
                self.hasUnresolvedReloadContentFailure = false
                // F-11: Preserve `failedContentRevision` & `failedContentOriginatedFromTail` on
                // notice dismissal so unchanged invalid bytes stay metadata-only until a new
                // disk revision arrives or the user triggers an explicit manual Reload.
                self.reloadContentRecoveryRetryRemaining = 0
            }
        } else if kind == .previewLimit || kind == .previewLimitBeyondApp {
            onDismiss = { [weak self] in
                self?.dismissedLimitIncidentKind = kind
            }
        } else {
            onDismiss = nil
        }
        // Q34-12: Assign an explicit notice group to document-read `.fileRead` errors so a later
        // `"open-document"` / `"preflight-size"` handoff failure never removes the original decoding report.
        let groupKey: String? = (kind == .fileRead) ? "document-read" : nil
        // Apply the known host size limit across ALL incident kinds (not only limit notices) so
        // relative-link or renderer errors on >32 MiB files offer Reveal in Finder instead of Open in FluxMarkdown (Q8-06).
        // R46 F-04: Honor an explicit per-notice verdict override when unmonitored probing kept state `.unknown`.
        let isBeyondAppLimit = isBeyondAppLimitOverride ?? isObservedBeyondAppLimit
        switch PreviewLimitNotice.recovery(for: kind, followAvailable: followEligible, isBeyondAppLimit: isBeyondAppLimit) {
        case .follow:
            weak var mountedNotice: IncidentNotice?
            mountedNotice = IncidentNotice.attach(to: view, incident: incident, recoveryTitle: "Follow Changes", recovery: { [weak self] in
                guard let self, self.followEligible else { return }
                mountedNotice?.removeFromSuperview()
                self.startOrResumeFollowingFromRecovery()
            }, dismissesOnRecovery: false, onDismiss: onDismiss, noticeGroupKey: groupKey)
        case .revealInFinder:
            weak var mountedNotice: IncidentNotice?
            let revealGuidance = guidanceOverride
                ?? ((kind == .previewLimit || kind == .previewLimitBeyondApp || kind == .search || kind == .link || kind == .images)
                    ? PreviewLimitNotice.revealGuidance
                    : nil)
            mountedNotice = IncidentNotice.attach(to: view, incident: incident, guidance: revealGuidance, recoveryTitle: PreviewLimitNotice.revealTitle, recovery: { [weak self] in
                guard let self, let url = self.currentURL else { return }
                if self.customFileRevealerForTesting != nil {
                    mountedNotice?.removeFromSuperview()
                    self.fileRevealer(url)
                } else {
                    // Keep the notice and feedback entry mounted until async reveal confirms the
                    // file still exists; on disappearance, surface missing-parent/copy-path recovery (Q22-35).
                    self.revealDocumentInFinderWithRecovery(url) {
                        mountedNotice?.removeFromSuperview()
                    }
                }
            }, dismissesOnRecovery: false, onDismiss: onDismiss, noticeGroupKey: groupKey)
        case .openInApp:
            let guidance = guidanceOverride
                ?? (kind == .images ? unreadableImageCause?.guidance
                    : kind == .previewLimit && !followEligible ? PreviewLimitNotice.openInAppGuidance
                    : kind == .link ? "QuickLook preview does not support link navigation" : nil)
            let capturedDocGen = documentGeneration
            let capturedURL = currentURL
            let isLimitNotice = (kind == .previewLimit || kind == .previewLimitBeyondApp)
            readingOpenNoticeAttemptCounter &+= 1
            let noticeAttemptID = readingOpenNoticeAttemptCounter
            weak var mountedNotice: IncidentNotice?
            mountedNotice = IncidentNotice.attach(to: view, incident: incident, guidance: guidance, recoveryTitle: "Open in FluxMarkdown", recovery: { [weak self] in
                guard let self, let url = self.currentURL,
                      self.documentGeneration == capturedDocGen,
                      url == capturedURL else { return }
                // Bind same-document "Open in FluxMarkdown" recovery to documentGeneration + URL
                // and keep the action active while the truncated snapshot remains displayed, even if
                // a smaller replacement read has not yet committed (S5-05, Q7-13, Q8-06, Q17-05, Q23-10).
                if isLimitNotice {
                    let activeTruncated = self.hasCommittedUsableRenderForCurrentDocument
                        ? self.displayedPreviewIsTruncated
                        : self.previewIsTruncated
                    guard activeTruncated else { return }
                }
                self.launchReadingDocumentAfterLimitCheck(
                    url: url,
                    capturedDocGen: capturedDocGen,
                    incident: incident,
                    kind: kind,
                    isLimitNotice: isLimitNotice,
                    preferFinderOnLimit: false,
                    noticeAttemptID: noticeAttemptID,
                    onSuccess: { mountedNotice?.removeFromSuperview() }
                )
            }, dismissesOnRecovery: false, onDismiss: { [weak self] in
                guard let self else {
                    onDismiss?()
                    return
                }
                // QS-09: Cancel BOTH any pending host launch AND any pending size preflight owned
                // by this dismissed notice without disturbing independent diagram-save waiters.
                if self.activeReadingOpenNoticeAttempt == noticeAttemptID,
                   let activeOpen = self.activeReadingOpenKey,
                   activeOpen.docGen == capturedDocGen, activeOpen.url == capturedURL {
                    self.activeReadingOpenToken &+= 1
                    self.activeReadingOpenKey = nil
                    self.activeReadingOpenNoticeAttempt = nil
                }
                if self.activeReadingLimitRecheckNoticeAttempt == noticeAttemptID,
                   let recheckToken = self.activeReadingLimitRecheckToken {
                    self.activeReadingLimitRecheckToken = nil
                    self.activeReadingLimitRecheckKey = nil
                    self.activeReadingLimitRecheckNoticeAttempt = nil
                    for probe in self.activePhysicalReadingLimitProbes {
                        probe.detachWaiter(ownerKey: "open-reading", token: recheckToken)
                    }
                }
                onDismiss?()
            }, noticeGroupKey: groupKey)
        }
    }

    /// Evaluates `isObservedBeyondAppLimit` and, when the observed size is `.unstable`, `.unknown`,
    /// or `.failed`, performs ONE bounded coalesced metadata size recheck off-main before launching
    /// the host app so oversized (>32 MiB) documents never bypass the host limit and slow volumes
    /// never queue duplicate windows (Q17-05, Q22-32, Q22-33).
    private func launchReadingDocumentAfterLimitCheck(
        url: URL,
        capturedDocGen: Int,
        incident: ErrorIncident,
        kind: FailureKind,
        isLimitNotice: Bool,
        preferFinderOnLimit: Bool,
        recheckDepth: Int = 0,
        noticeAttemptID: UInt64? = nil,
        onSuccess: (() -> Void)? = nil
    ) {
        // Q30-11: Coalesce duplicate "Open in FluxMarkdown" launches while an open for the same
        // document and URL is already in flight (both on direct launches and preflight rechecks).
        if let activeOpen = activeReadingOpenKey,
           activeOpen.docGen == capturedDocGen,
           activeOpen.url == url {
            return
        }
        let handleOversized: () -> Void = { [weak self] in
            guard let self else { return }
            if preferFinderOnLimit {
                self.fileRevealer(url)
            } else {
                let oversizedIncident = isLimitNotice ? self.errorRegistry.nativeFailure(.previewLimitBeyondApp) : incident
                IncidentNotice.attachDocumentHandoffFailure(to: self.view, incident: oversizedIncident, fileURL: url, isOversized: true)
            }
        }
        let launchHost: () -> Void = { [weak self] in
            guard let self else { return }
            if let activeOpen = self.activeReadingOpenKey,
               activeOpen.docGen == capturedDocGen,
               activeOpen.url == url {
                return
            }
            self.activeReadingOpenToken &+= 1
            let launchToken = self.activeReadingOpenToken
            self.activeReadingOpenKey = (docGen: capturedDocGen, url: url)
            self.activeReadingOpenNoticeAttempt = noticeAttemptID
            self.performReadingDocumentOpen(url) { [weak self] outcome in
                guard let self,
                      self.documentGeneration == capturedDocGen,
                      self.currentURL == url,
                      self.activeReadingOpenToken == launchToken else { return }
                if let activeOpen = self.activeReadingOpenKey,
                   activeOpen.docGen == capturedDocGen,
                   activeOpen.url == url {
                    self.activeReadingOpenKey = nil
                    self.activeReadingOpenNoticeAttempt = nil
                }
                switch outcome {
                case .confirmed, .confirmedTrackingPending:
                    self.removeOpenDocumentHandoffNotices()
                    onSuccess?()
                case .failed, .unconfirmedTimeout:
                    let oversized = (kind == .previewLimitBeyondApp) || self.isObservedBeyondAppLimit
                    // Q30-12: Capture a fresh open-document incident (`stage: "open-document"`)
                    // for failed or timed-out reading launches instead of mislabeling them as the
                    // earlier truncation incident; `attachDocumentHandoffFailure` uses
                    // `preserveOtherKinds: true` so the truncation notice remains accessible too.
                    let openError: Error? = outcome == .unconfirmedTimeout
                        ? NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                        : nil
                    let handoffIncident = self.errorRegistry.nativeFailure(
                        .fileRead,
                        phase: outcome == .unconfirmedTimeout ? .timeout : .failed,
                        error: openError,
                        stage: "open-document"
                    )
                    IncidentNotice.attachDocumentHandoffFailure(
                        to: self.view,
                        incident: handoffIncident,
                        fileURL: url,
                        isOversized: oversized,
                        unconfirmed: outcome == .unconfirmedTimeout
                    )
                }
            }
        }
        let requiresLiveSizeRecheck = requiresLiveSizeRecheckForHandoff
        // Q34-04, R42 F-10: Do not reject paused/waiting or status-probe-suspended previews using
        // an obsolete >32 MiB size; check live size on disk first so rotated/shrunk files can open.
        if isObservedBeyondAppLimit && !requiresLiveSizeRecheck {
            handleOversized()
            return
        }
        let needsFreshSizeRecheck: Bool
        switch previewFileSizeState {
        case .unstable, .unknown, .failed:
            needsFreshSizeRecheck = true
        case .stable:
            // Paused/waiting or status-probe-suspended previews keep the displayed revision's
            // `.stable` size; recheck current size before launching the host app (Q28-04, R42 F-10).
            needsFreshSizeRecheck = requiresLiveSizeRecheck
        }
        if needsFreshSizeRecheck {
            let pathKey = url.standardizedFileURL.path
            // Coalesce repeated clicks while an equivalent bounded metadata recheck waiter is still active (Q22-33).
            if activeReadingLimitRecheckToken != nil,
               let activeKey = activeReadingLimitRecheckKey,
               activeKey.docGen == capturedDocGen,
               activeKey.url == url {
                return
            }
            readingLimitRecheckTokenCounter &+= 1
            let recheckToken = readingLimitRecheckTokenCounter
            activeReadingLimitRecheckToken = recheckToken
            activeReadingLimitRecheckKey = (docGen: capturedDocGen, url: url)
            activeReadingLimitRecheckNoticeAttempt = noticeAttemptID
            let capturedReadEpoch = previewReadEpoch
            let capturedSizeEpoch = previewSizeObservationEpoch
            let knownOriginallySymlink = currentURLOriginallySymlink
            let metadataLookup = metadataLookupForTesting
            let revLookup = readingLimitRecheckForTesting
            let timeoutSeconds = fileReadTimeoutIntervalForTesting ?? fileReadTimeoutInterval
            var settled = false
            let showPreflightSizeRecovery: (Error) -> Void = { [weak self] error in
                guard let self else { return }
                let isTimeout = (error as NSError).domain == NSPOSIXErrorDomain && (error as NSError).code == Int(ETIMEDOUT)
                let preflightIncident = self.errorRegistry.nativeFailure(
                    .fileRead,
                    error: error,
                    reason: .operationFailed,
                    stage: "preflight-size"
                )
                let guidanceKey = isTimeout
                    ? "Could not check the file size in time before opening FluxMarkdown. Try again, or reveal the file in Finder."
                    : "Could not check the file size before opening FluxMarkdown. Try again, or reveal the file in Finder."
                weak var preflightNotice: IncidentNotice?
                let notice = IncidentNotice.attach(
                    to: self.view,
                    incident: preflightIncident,
                    guidance: guidanceKey,
                    recoveryTitle: "Try Again",
                    recovery: { [weak self] in
                        guard let self,
                              self.documentGeneration == capturedDocGen,
                              self.currentURL == url else { return }
                        preflightNotice?.removeFromSuperview()
                        self.launchReadingDocumentAfterLimitCheck(
                            url: url,
                            capturedDocGen: capturedDocGen,
                            incident: incident,
                            kind: kind,
                            isLimitNotice: isLimitNotice,
                            preferFinderOnLimit: preferFinderOnLimit,
                            noticeAttemptID: noticeAttemptID,
                            onSuccess: onSuccess
                        )
                    },
                    dismissesOnRecovery: false,
                    preserveOtherKinds: true,
                    noticeGroupKey: "preflight-size"
                )
                preflightNotice = notice
                notice.addSecondaryActionButton(titleKey: PreviewLimitNotice.revealTitle) { [weak self] in
                    guard let self,
                          self.documentGeneration == capturedDocGen,
                          self.currentURL == url else { return }
                    if self.customFileRevealerForTesting != nil {
                        preflightNotice?.removeFromSuperview()
                        self.fileRevealer(url)
                    } else {
                        self.revealDocumentInFinderWithRecovery(url) {
                            preflightNotice?.removeFromSuperview()
                        }
                    }
                }
            }
            let finishRecheck: (Result<UInt64, Error>, UInt64?) -> Void = { [weak self] result, preDeliverySizeEpoch in
                guard !settled else { return }
                settled = true
                guard let self,
                      self.documentGeneration == capturedDocGen,
                      self.currentURL == url,
                      self.activeReadingLimitRecheckToken == recheckToken else { return }
                self.activeReadingLimitRecheckToken = nil
                self.activeReadingLimitRecheckKey = nil
                self.activeReadingLimitRecheckNoticeAttempt = nil
                let observedEpochForCheck = preDeliverySizeEpoch ?? self.previewSizeObservationEpoch
                // Recheck the latest known size state BEFORE using any in-flight lookup so an
                // oversized replacement observed while this probe ran immediately routes to Finder
                // recovery instead of opening the host app (Q26-05).
                if observedEpochForCheck != capturedSizeEpoch && self.isObservedBeyondAppLimit {
                    handleOversized()
                    return
                }
                // If any newer size observation or snapshot arrived while this preflight ran,
                // never decide from the obsolete lookup — re-evaluate up to budget, and if the
                // budget runs out while the file keeps changing, surface size-check recovery
                // instead of falling through to `launchHost()` (Q23-08, Q26-05).
                if observedEpochForCheck != capturedSizeEpoch || self.previewReadEpoch != capturedReadEpoch {
                    if recheckDepth < 2 {
                        self.launchReadingDocumentAfterLimitCheck(
                            url: url,
                            capturedDocGen: capturedDocGen,
                            incident: incident,
                            kind: kind,
                            isLimitNotice: isLimitNotice,
                            preferFinderOnLimit: preferFinderOnLimit,
                            recheckDepth: recheckDepth + 1,
                            noticeAttemptID: noticeAttemptID,
                            onSuccess: onSuccess
                        )
                    } else {
                        showPreflightSizeRecovery(NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN)))
                    }
                    return
                }
                switch result {
                case .success(let freshSize):
                    // Q34-04 & R46 F-04: Replace stale size state with the fresh measurement,
                    // sharing the same unmonitored caching policy as Search: only cache `.stable` /
                    // `.unstable` when `pollingTimer != nil` can invalidate subsequent size changes;
                    // when unmonitored, leave state `.unknown` so later Search/Open re-probes.
                    self.previewFileSize = freshSize
                    self.previewSizeObservationEpoch &+= 1
                    if freshSize > UInt64(BoundedFileReader.documentLimit) {
                        self.previewFileSizeState = (self.pollingTimer != nil) ? .unstable(lastObserved: freshSize) : .unknown
                        handleOversized()
                    } else {
                        self.previewFileSizeState = (self.pollingTimer != nil) ? .stable(freshSize) : .unknown
                        launchHost()
                    }
                case .failure(let error):
                    // Report size-preflight failure/timeout with its own `preflight-size` incident
                    // and guidance instead of falsely describing it as an unconfirmed app launch (Q23-21).
                    showPreflightSizeRecovery(error)
                }
            }
            // Coalesce physical size probes for matching `(docGen, pathKey, startReadEpoch, startSizeEpoch)`
            // so a later waiter never reuses a probe started before a newer Find/read observation (Q27-09, Q34-05).
            if let existingProbe = activePhysicalReadingLimitProbes.first(where: {
                $0.docGen == capturedDocGen
                    && $0.pathKey == pathKey
                    && $0.startReadEpoch == capturedReadEpoch
                    && $0.startSizeEpoch == capturedSizeEpoch
            }) {
                existingProbe.attachWaiter(ownerKey: "open-reading", token: recheckToken, timeout: timeoutSeconds, handler: finishRecheck)
                return
            }
            let maxCap = max(1, maxPhysicalReadingLimitProbesForTesting ?? defaultMaxPhysicalReadingLimitProbes)
            guard tryAcquireReadingLimitProbeSlot(maxCap: maxCap) else {
                finishRecheck(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))), nil)
                return
            }
            let probe = ActivePhysicalReadingLimitProbe(
                docGen: capturedDocGen,
                pathKey: pathKey,
                startReadEpoch: capturedReadEpoch,
                startSizeEpoch: capturedSizeEpoch
            )
            probe.onAllWaitersRetired = { [weak self, weak probe] in
                guard let self, let probe else { return }
                self.retireReadingLimitProbeToStalled(probe)
            }
            activePhysicalReadingLimitProbes.append(probe)
            probe.attachWaiter(ownerKey: "open-reading", token: recheckToken, timeout: timeoutSeconds, handler: finishRecheck)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result<UInt64, Error> {
                    if let revLookup {
                        return try revLookup(url)
                    }
                    let rejectSymlink = self?.resolveRejectSymlinkOffMain(
                        knownOriginallySymlink: knownOriginallySymlink,
                        url: url,
                        capturedDocGen: capturedDocGen,
                        metadataLookup: metadataLookup
                    ) ?? !(knownOriginallySymlink ?? false)
                    return try PreviewFileReader.revision(at: url, rejectSymlink: rejectSymlink).size
                }
                if let self {
                    self.finishReadingLimitProbeSlot(probe)
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.activePhysicalReadingLimitProbes.removeAll { $0 === probe }
                    probe.deliver(result, preDeliverySizeEpoch: self.previewSizeObservationEpoch)
                }
            }
            return
        }
        launchHost()
    }

    /// Bounded metadata-only size preflight for diagram Save PNG/SVG actions in Quick Look so a
    /// paused Follow preview whose file grew past 32 MiB offers local Copy PNG instead of launching
    /// a document the host app will reject (Q31-05), AND a paused file that later shrinks back
    /// under 32 MiB updates the observed size and re-enables host saving (Q32-03), while honoring
    /// shared pre-delivery epochs so an older probe can never overwrite a newer oversized result (Q33-01).
    private func preflightDiagramOpenForReading(
        url: URL,
        capturedDocGen: Int,
        generation: String,
        recheckDepth: Int = 0,
        deadlineUptime: TimeInterval? = nil,
        completion: @escaping (DiagramOpenPreflightOutcome) -> Void
    ) {
        if isObservedBeyondAppLimit && !requiresLiveSizeRecheckForHandoff {
            completion(.oversized)
            return
        }
        // QS-08: Bind the entire diagram preflight (including epoch-drift retries) to ONE monotonic
        // deadline so chained probes can never exceed the renderer's stage timeout and launch the
        // host app after the renderer has already reported failure.
        let stageTimeout = fileReadTimeoutIntervalForTesting ?? fileReadTimeoutInterval
        let effectiveDeadline = deadlineUptime ?? (ProcessInfo.processInfo.systemUptime + stageTimeout)
        let remainingTimeout = effectiveDeadline - ProcessInfo.processInfo.systemUptime
        guard remainingTimeout > 0 else {
            completion(.failed(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
            return
        }
        let pathKey = url.standardizedFileURL.path
        let knownOriginallySymlink = currentURLOriginallySymlink
        let metadataLookup = metadataLookupForTesting
        let revLookup = readingLimitRecheckForTesting
        let capturedReadEpoch = previewReadEpoch
        let capturedSizeEpoch = previewSizeObservationEpoch
        readingLimitRecheckTokenCounter &+= 1
        let recheckToken = readingLimitRecheckTokenCounter
        let ownerKey = "diagram-export:\(recheckToken)"
        var settled = false
        let finish: (Result<UInt64, Error>, UInt64?) -> Void = { [weak self] result, preDeliverySizeEpoch in
            guard !settled else { return }
            settled = true
            guard let self,
                  self.documentGeneration == capturedDocGen,
                  self.currentURL == url,
                  self.errorRegistry.scope.uuidString == generation else {
                completion(.failed(CocoaError(.userCancelled)))
                return
            }
            let observedEpochForCheck = preDeliverySizeEpoch ?? self.previewSizeObservationEpoch
            // Q33-01: Never overwrite a newer size observation or read epoch with an older diagram
            // probe result; if newer evidence already exceeds 32 MiB, return `.oversized` immediately.
            if observedEpochForCheck != capturedSizeEpoch && self.isObservedBeyondAppLimit {
                completion(.oversized)
                return
            }
            if ProcessInfo.processInfo.systemUptime >= effectiveDeadline {
                completion(.failed(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
                return
            }
            if observedEpochForCheck != capturedSizeEpoch || self.previewReadEpoch != capturedReadEpoch {
                if recheckDepth < 2 {
                    self.preflightDiagramOpenForReading(
                        url: url,
                        capturedDocGen: capturedDocGen,
                        generation: generation,
                        recheckDepth: recheckDepth + 1,
                        deadlineUptime: effectiveDeadline,
                        completion: completion
                    )
                } else {
                    completion(.failed(NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))))
                }
                return
            }
            switch result {
            case .success(let freshSize):
                self.previewFileSize = freshSize
                self.previewSizeObservationEpoch &+= 1
                if freshSize > UInt64(BoundedFileReader.documentLimit) {
                    self.previewFileSizeState = .unstable(lastObserved: freshSize)
                    completion(.oversized)
                } else {
                    self.previewFileSizeState = .stable(freshSize)
                    completion(.allowHost)
                }
            case .failure(let error):
                completion(.failed(error))
            }
        }
        // Q34-05: Reuse a physical reading-limit probe ONLY when both read and size epochs match,
        // so a later diagram save never joins a stale probe started before a newer Find/read observation.
        if let existingProbe = activePhysicalReadingLimitProbes.first(where: {
            $0.docGen == capturedDocGen
                && $0.pathKey == pathKey
                && $0.startReadEpoch == capturedReadEpoch
                && $0.startSizeEpoch == capturedSizeEpoch
        }) {
            existingProbe.attachWaiter(ownerKey: ownerKey, token: recheckToken, timeout: remainingTimeout, handler: finish)
            return
        }
        let maxCap = max(1, maxPhysicalReadingLimitProbesForTesting ?? defaultMaxPhysicalReadingLimitProbes)
        guard tryAcquireReadingLimitProbeSlot(maxCap: maxCap) else {
            finish(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))), nil)
            return
        }
        let probe = ActivePhysicalReadingLimitProbe(
            docGen: capturedDocGen,
            pathKey: pathKey,
            startReadEpoch: capturedReadEpoch,
            startSizeEpoch: capturedSizeEpoch
        )
        probe.onAllWaitersRetired = { [weak self, weak probe] in
            guard let self, let probe else { return }
            self.retireReadingLimitProbeToStalled(probe)
        }
        activePhysicalReadingLimitProbes.append(probe)
        probe.attachWaiter(ownerKey: ownerKey, token: recheckToken, timeout: remainingTimeout, handler: finish)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result<UInt64, Error> {
                if let revLookup {
                    return try revLookup(url)
                }
                let rejectSymlink = self?.resolveRejectSymlinkOffMain(
                    knownOriginallySymlink: knownOriginallySymlink,
                    url: url,
                    capturedDocGen: capturedDocGen,
                    metadataLookup: metadataLookup
                ) ?? !(knownOriginallySymlink ?? false)
                return try PreviewFileReader.revision(at: url, rejectSymlink: rejectSymlink).size
            }
            if let self {
                self.finishReadingLimitProbeSlot(probe)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.activePhysicalReadingLimitProbes.removeAll { $0 === probe }
                probe.deliver(result, preDeliverySizeEpoch: self.previewSizeObservationEpoch)
            }
        }
    }

    internal var readingLimitRecheckForTesting: ((URL) throws -> UInt64)?
    private var previewIsTruncated = false
    /// Resource generation whose image read failed so switching Source <-> Preview with fresh
    /// resources clears stale warnings cleanly while preserving new failures in the active generation (Q18-10).
    private var failedImageResourceGeneration: Int?
    /// Resource generation whose background image analysis timed out before completion, tracked
    /// separately from confirmed image load failures so prose-only documents never report missing images (Q33-08).
    private var incompleteImageAnalysisGeneration: Int?
    /// Image read failure latched on a staged next-render generation before DOM commit (Q29-05).
    private var pendingStagedFailedImageResourceGeneration: Int?
    /// Monotonic token, in-flight coalescing key, and bounded fallback tracker for live `window.setFontSize` updates (Q29-12).
    private var fontSizeUpdateToken: UInt64 = 0
    private var inFlightFontSizeUpdate: (docGen: Int, fontSize: Double, revision: UInt64)?
    private var fontSizeFallbackRetriedRevision: UInt64?
    private var previewHasUnreadableImages: Bool {
        get {
            guard let failedGen = failedImageResourceGeneration else { return false }
            return failedGen > 0 && failedGen == activeImageResourceGeneration
        }
        set {
            if newValue {
                if activeImageResourceGeneration > 0 {
                    failedImageResourceGeneration = activeImageResourceGeneration
                }
            } else {
                failedImageResourceGeneration = nil
            }
        }
    }
    /// Precomputed cause for the last render's missing local images (outside home, absolute path, or missing file).
    private var unreadableImageCause: UnreadableImageCause?
    /// Follow keeps a clean view of the end: the missing-image warning waits until Follow is off.
    private var showsImageWarning: Bool { previewHasUnreadableImages && !followState.enabled }
    /// The limit applied to the current read, named by the incomplete-preview notice.
    private var previewReadLimit = MarkdownPreviewPolicy.previewLimit
    private var previewRevision: PreviewFileRevision?
    private var lastTailSnapshot: PreviewFileReader.Snapshot?
    private var didReceiveHandshakeForCurrentLoad = false
    /// Size of the file at the last complete read, and where a tail window starts/ends in it.
    private var previewFileSize: UInt64 = 0
    /// Observed file size belonging specifically to the currently staged/displayed text window
    /// (kept distinct from `previewFileSizeState` so cancelling a newer larger snapshot restores
    /// the visible text's exact scope while retaining newer app-limit observations; Q26-03, Q26-11).
    private var windowObservedFileSize: UInt64 = 0
    private var previewFileSizeState: PreviewFileSizeState = .unknown
    private var hasLoadedPreviewFileSize: Bool {
        if case .stable = previewFileSizeState { return true }
        return false
    }
    private var isObservedBeyondAppLimit: Bool {
        switch previewFileSizeState {
        case .stable(let sz), .unstable(let sz):
            return sz > UInt64(BoundedFileReader.documentLimit)
        case .unknown, .failed:
            return false
        }
    }
    private var windowStartByte: UInt64 = 0
    private var windowOmitsLeadingContent = false
    private var windowEndByte: UInt64 = 0
    private var windowStartLine = 0
    private var windowStartLineUnknown = false
    private var windowHasIncompleteTrailingSequence = false
    /// Displayed window/truncation metadata published ONLY on DOM commit (or initial display) so
    /// a failed candidate replacement render never drops the visible preview's limit warning (Q22-23).
    private var displayedPreviewIsTruncated = false
    private var displayedWindowStartByte: UInt64 = 0
    private var displayedWindowOmitsLeadingContent = false
    private var displayedWindowEndByte: UInt64 = 0
    private var displayedWindowStartLine: Int = 0
    private var displayedWindowStartLineUnknown: Bool = false
    private var displayedPreviewFileSize: UInt64 = 0
    private var displayedReadLimit = MarkdownPreviewPolicy.previewLimit
    private var displayedHasIncompleteTrailingSequence = false
    private var showsTailWindow: Bool { windowOmitsLeadingContent }
    private var displayedShowsTailOrIncomplete: Bool {
        let activeStart = hasCommittedUsableRenderForCurrentDocument ? displayedWindowStartByte : windowStartByte
        let activeOmitsLeading = hasCommittedUsableRenderForCurrentDocument ? displayedWindowOmitsLeadingContent : windowOmitsLeadingContent
        let activeEnd = hasCommittedUsableRenderForCurrentDocument ? displayedWindowEndByte : windowEndByte
        let activeSize = hasCommittedUsableRenderForCurrentDocument ? displayedPreviewFileSize : previewFileSize
        let activeIncomplete = hasCommittedUsableRenderForCurrentDocument ? displayedHasIncompleteTrailingSequence : windowHasIncompleteTrailingSequence
        let sampledEnd = max(activeStart, activeEnd)
        // Q31-15 & R60 Q-F06: Use `omitsLeadingContent` (never raw byte offset > 0, which can be
        // a BOM-only cut) while keeping pending-bytes & incomplete-scalar checks intact.
        return activeOmitsLeading || activeIncomplete || activeSize > sampledEnd
    }
    /// Leaving the end of a file for its beginning starts at the top, not at the old offset.
    private var scrollToTopAfterRender = false

    private func byteCount(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }
    private var limitNotice: String {
        let status = followEligible ? PreviewLimitNotice.headStatus : PreviewLimitNotice.limitedHeadStatus
        let activeLimit = hasCommittedUsableRenderForCurrentDocument ? displayedReadLimit : previewReadLimit
        let activeSize = hasCommittedUsableRenderForCurrentDocument ? displayedPreviewFileSize : previewFileSize
        return String(format: NSLocalizedString(status, comment: "QuickLook truncation notice"),
               byteCount(min(UInt64(activeLimit), activeSize)), byteCount(activeSize))
    }
    private var tailNotice: String {
        // Compute displayed window bytes from the decoded visible end (`displayedEndByte`), never inflating
        // with newer unrendered bytes or trimmed incomplete trailing scalars (Q18-11, Q22-09, Q22-23).
        let activeStart = hasCommittedUsableRenderForCurrentDocument ? displayedWindowStartByte : windowStartByte
        let activeEnd = hasCommittedUsableRenderForCurrentDocument ? displayedWindowEndByte : windowEndByte
        let activeSize = hasCommittedUsableRenderForCurrentDocument ? displayedPreviewFileSize : previewFileSize
        let activeIncomplete = hasCommittedUsableRenderForCurrentDocument ? displayedHasIncompleteTrailingSequence : windowHasIncompleteTrailingSequence
        let sampledEnd = max(activeStart, activeEnd)
        let shownBytes = sampledEnd - activeStart
        let formatKey = (activeSize > sampledEnd || activeIncomplete)
            ? PreviewLimitNotice.tailPendingStatus
            : PreviewLimitNotice.tailStatus
        return String(format: NSLocalizedString(formatKey, comment: "QuickLook tail window status"),
               byteCount(shownBytes), byteCount(activeSize))
    }

    /// Records where a read came from, for the notices, the renderer's line numbers and Follow.
    /// Keeps `previewRevision` at the opening revision so appended bytes still render on the next
    /// poll while propagating any larger `observedPostReadSize` immediately to size eligibility,
    /// recording the decoded `displayedEndByte` and incomplete-suffix flag (Q17-06, Q18-11, Q22-09, Q22-23).
    private func applyWindow(_ snapshot: PreviewFileReader.Snapshot, limit: Int, publishDisplayedImmediately: Bool = true) {
        previewReadEpoch &+= 1
        previewSizeObservationEpoch &+= 1
        previewRevision = snapshot.revision
        lastTailSnapshot = snapshot.tailCheckpoint != nil ? snapshot : nil
        previewReadLimit = limit
        let observedPostReadSize = snapshot.observedPostReadSize ?? snapshot.size
        let effectiveObservedSize = max(snapshot.size, observedPostReadSize)
        previewFileSize = effectiveObservedSize
        windowObservedFileSize = effectiveObservedSize
        if snapshot.changedDuringRead || observedPostReadSize > snapshot.size {
            previewFileSizeState = .unstable(lastObserved: effectiveObservedSize)
        } else {
            previewFileSizeState = .stable(effectiveObservedSize)
            unstableSearchRecheckAttempts = 0
        }
        windowStartByte = snapshot.startByte
        windowOmitsLeadingContent = snapshot.omitsLeadingContent
        windowEndByte = snapshot.displayedEndByte
        windowStartLine = snapshot.startLine
        windowStartLineUnknown = snapshot.prefixScanBounded
        windowHasIncompleteTrailingSequence = snapshot.hasIncompleteTrailingSequence
        previewIsTruncated = snapshot.isTruncated
        if publishDisplayedImmediately || !hasCommittedUsableRenderForCurrentDocument {
            lastCommittedPreviewRevision = snapshot.revision
            lastCommittedTailSnapshot = snapshot.tailCheckpoint != nil ? snapshot : nil
            displayedPreviewIsTruncated = snapshot.isTruncated
            displayedWindowStartByte = snapshot.startByte
            displayedWindowOmitsLeadingContent = snapshot.omitsLeadingContent
            displayedWindowEndByte = snapshot.displayedEndByte
            displayedWindowStartLine = snapshot.startLine
            displayedWindowStartLineUnknown = snapshot.prefixScanBounded
            displayedPreviewFileSize = effectiveObservedSize
            displayedReadLimit = limit
            displayedHasIncompleteTrailingSequence = snapshot.hasIncompleteTrailingSequence
        }
    }

    private func updateTruncationNotice(_ truncated: Bool, presentIncident: Bool = true) {
        if !hasCommittedUsableRenderForCurrentDocument {
            displayedPreviewIsTruncated = truncated
        }
        let effectiveTruncated = hasCommittedUsableRenderForCurrentDocument ? displayedPreviewIsTruncated : truncated
        if currentURL?.pathExtension.lowercased() == "tsv" {
            truncationNotice?.isHidden = true
            layoutTruncationNotice()
            return // TSV carries its bounded notice inside the rendered/exported content.
        }
        if truncationNotice == nil {
            let label = NSTextField(wrappingLabelWithString: limitNotice)
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            label.setAccessibilityLabel(label.stringValue)
            view.addSubview(label)
            truncationNotice = label
        }
        truncationNotice?.stringValue = effectiveTruncated ? limitNotice
            : showsImageWarning ? NSLocalizedString("Some local images could not be read. Use Open with FluxMarkdown above to view the document.", comment: "QuickLook resource notice")
            : tailNotice
        truncationNotice?.setAccessibilityLabel(truncationNotice?.stringValue)
        // A tail window or pending trailing scalar is a status line only; it raises no incident.
        truncationNotice?.isHidden = !effectiveTruncated && !showsImageWarning && !displayedShowsTailOrIncomplete
        layoutTruncationNotice()
        if presentIncident && (effectiveTruncated || showsImageWarning) {
            let activeSize = hasCommittedUsableRenderForCurrentDocument ? displayedPreviewFileSize : previewFileSize
            showFailure(effectiveTruncated ? PreviewLimitNotice.failureKind(fileSize: activeSize) : .images)
        }
    }

    private func refreshLimitRecovery() {
        let effectiveTruncated = hasCommittedUsableRenderForCurrentDocument ? displayedPreviewIsTruncated : previewIsTruncated
        guard effectiveTruncated else { return }
        let activeSize = hasCommittedUsableRenderForCurrentDocument ? displayedPreviewFileSize : previewFileSize
        let expectedKind = PreviewLimitNotice.failureKind(fileSize: activeSize)
        let existingLimitNotice = view.subviews.compactMap { $0 as? IncidentNotice }
            .first {
                !$0.isFallbackOverlay
                    && $0.noticeGroupKey != "diagram-export"
                    && $0.incidentForTesting.stage != "export-diagram"
                    && [.previewLimit, .previewLimitBeyondApp].contains($0.failureKind)
            }
        let expectedTitle: String
        let expectedGuidanceKey: String?
        switch PreviewLimitNotice.recovery(for: expectedKind, followAvailable: followEligible, isBeyondAppLimit: isObservedBeyondAppLimit) {
        case .follow:
            expectedTitle = ErrorFeedback.text("Follow Changes")
            expectedGuidanceKey = nil
        case .revealInFinder:
            expectedTitle = ErrorFeedback.text(PreviewLimitNotice.revealTitle)
            expectedGuidanceKey = PreviewLimitNotice.revealGuidance
        case .openInApp:
            expectedTitle = ErrorFeedback.text("Open in FluxMarkdown")
            expectedGuidanceKey = (expectedKind == .previewLimit && !followEligible) ? PreviewLimitNotice.openInAppGuidance : nil
        }
        let needsReattach = existingLimitNotice != nil
            && (existingLimitNotice?.failureKind != expectedKind || existingLimitNotice?.primaryRecoveryTitleForTesting != expectedTitle)
        // Q30-10: When Follow eligibility changes (e.g., Preview -> Source or expanded -> compact)
        // while the kind and primary recovery title remain identical, refresh the guidance key in
        // place so we never instruct the user to click a hidden Follow button.
        if !needsReattach, let existingLimitNotice {
            existingLimitNotice.updateGuidanceKey(expectedGuidanceKey)
        }
        updateTruncationNotice(true, presentIncident: needsReattach)
    }

    private func layoutTruncationNotice() {
        guard let webView else { return }
        let effectiveTruncated = hasCommittedUsableRenderForCurrentDocument ? displayedPreviewIsTruncated : previewIsTruncated
        let height: CGFloat = currentURL?.pathExtension.lowercased() != "tsv" && (effectiveTruncated || showsImageWarning || displayedShowsTailOrIncomplete) ? 52 : 0
        // Reserve bottom space for truncation label so neither IncidentNotice nor telemetry disclosure overlaps it (Q8-14).
        IncidentNotice.setBottomInset(height, for: view)
        usage.setBottomInset(height)
        // Native chrome stays visible even when truncated Markdown ends in a code fence or image URI.
        webView.frame = NSRect(x: 0, y: height, width: view.bounds.width, height: max(0, view.bounds.height - height))
        truncationNotice?.frame = NSRect(x: 16, y: 8, width: max(0, view.bounds.width - 32), height: 36)
    }

    var pendingMarkdown: String?
    private var prevMarkdown: String? = nil
    var currentURL: URL?
    private var customSearchDocumentOpener: ((URL, @escaping (Bool) -> Void) -> Void)?
    internal var searchDocumentOutcomeOpener: ((URL, @escaping (SearchLaunchOutcome) -> Void) -> Void)?
    var searchDocumentOpener: (URL, @escaping (Bool) -> Void) -> Void {
        get { customSearchDocumentOpener ?? SearchLaunchClient.open }
        set { customSearchDocumentOpener = newValue }
    }
    private func performSearchDocumentOpen(_ url: URL, completion: @escaping (SearchLaunchOutcome) -> Void) {
        if let outcomeOpener = searchDocumentOutcomeOpener {
            outcomeOpener(url, completion)
        } else if let boolOpener = customSearchDocumentOpener {
            boolOpener(url) { completion($0 ? .confirmed : .failed) }
        } else {
            SearchLaunchClient.openWithOutcome(url, completion: completion)
        }
    }
    var searchLaunchFailureHandler: (() -> Void)?
    var isWebViewLoaded = false
    var isSearchReady = false
    private var pendingSearchRequest = false
    private var pendingSearchRequestBoundToDocument = false
    var currentZoomLevel: Double = 1.0
    var currentViewMode: ViewMode = .preview
    var rendererBundleSchemeHandler: RendererBundleSchemeHandler?
    var localSchemeHandler: LocalSchemeHandler?

    private var securityScopedURL: URL?
    private var isSecurityScopedAccessActive: Bool = false
    
    // MARK: - Size Persistence Constants (forwarded to QuickLookWindowSizing)

    public static let minimumPersistedWindowSize = QuickLookWindowSizing.minimumPersistedWindowSize

    public static func isSizeValidForPersistence(_ size: CGSize) -> Bool {
        QuickLookWindowSizing.isSizeValidForPersistence(size)
    }

    public static func clampPersistedSizeForRestore(_ size: CGSize?) -> CGSize? {
        QuickLookWindowSizing.clampPersistedSizeForRestore(size)
    }

    public static func shouldClearInvalidPersistedSize(_ size: CGSize?) -> Bool {
        QuickLookWindowSizing.shouldClearInvalidPersistedSize(size)
    }

    public override var acceptsFirstResponder: Bool {
        return false
    }
    
    private var handshakeWorkItem: DispatchWorkItem?
    private let handshakeTimeoutInterval: TimeInterval = 10.0
    
    private var saveSizeWorkItem: DispatchWorkItem?
    private var resizeTrackingWorkItem: DispatchWorkItem?
    private var currentSize: CGSize?
    /// Last validated user live-resize size; programmatic layouts never overwrite this (Q10-08).
    private var lastUserResizedSize: CGSize?

    private var isResizeTrackingEnabled = false
    private var didUserResizeSinceOpen = false
    /// Window currently undergoing an AppKit full-screen transition so a missed end notification
    /// on a detached window never suppresses live-resize saving in a replacement window (Q23-20).
    private var fullScreenTransitionWindowID: ObjectIdentifier?

    private func isFullScreenTransitionInProgress(for window: NSWindow) -> Bool {
        fullScreenTransitionWindowID == ObjectIdentifier(window)
    }

    // Track which window we saw a live resize start event for.
    // This prevents spurious saves from programmatic resizes.
    // We only persist size if we observe both willStartLiveResize AND
    // didEndLiveResize for the SAME window.
    private var sawLiveResizeStartForWindow: ObjectIdentifier?
    
    private let renderVersion = RenderVersionCounter()
    private var usage = UsageTelemetrySession(source: "quicklook")
    private var usageReady = false
    private let fileReadVersion = RenderVersionCounter()

    // MARK: - File Monitoring


    private var pollingTimer: Timer?
    
    private let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "MarkdownPreview")
    
    enum PreviewMode {
        case expanded   // Full QuickLook panel (spacebar press, large window)
        case compact    // Finder column-view / preview pane (small embedded view)
    }
    
    private var currentPreviewMode: PreviewMode = .expanded
    private static let compactWidthThreshold: CGFloat = 700
    private static let compactHeightThreshold: CGFloat = 500
    
    private var keyDownEventMonitor: Any?
    var eventMonitorInstaller: (NSEvent.EventTypeMask, @escaping (NSEvent) -> NSEvent?) -> Any? = { mask, handler in
        NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler)
    }
    var eventMonitorRemover: (Any) -> Void = { NSEvent.removeMonitor($0) }
    
    private var isFileReadInFlight: Bool { activeReloadReadOwner != nil }
    
    private func logScreenEnvironment(context: String) {
        #if DEBUG
        let allScreens = NSScreen.screens
        os_log("📊 [%{public}@] screens=%d preferred=(%.0fx%.0f)", log: logger, type: .debug,
               context, allScreens.count, preferredContentSize.width, preferredContentSize.height)
        #endif
    }
    
    public override init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        os_log("🔵 init(nibName:bundle:) called", log: logger, type: .debug)
        activeCopyGeneration = errorRegistry.scope.uuidString
        Self.localizationBootstrapper(AppearancePreference.validatedUILanguage(appearancePreferences.cachedSharedSnapshot()["uiLanguage"] as? String))
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        os_log("🔵 init(coder:) called", log: logger, type: .debug)
        activeCopyGeneration = errorRegistry.scope.uuidString
        Self.localizationBootstrapper(AppearancePreference.validatedUILanguage(appearancePreferences.cachedSharedSnapshot()["uiLanguage"] as? String))
    }
    
    private var themeButton: CircularToolbarButton!
    private var sourceButton: CircularToolbarButton!
    private var searchButton: CircularToolbarButton!
    private let shortcutViewID = UUID()
    private var helpButton: CircularToolbarButton!
    private var zoomInButton: CircularToolbarButton!
    private var zoomOutButton: CircularToolbarButton!
    private var resetZoomButton: CircularToolbarButton!
    private var reloadButton: CircularToolbarButton!
    private var followButton: CircularToolbarButton!
    private var followState = QuickLookFollowState()
    private var activeRenderBusyToken: Int?
    private var isRenderBusy: Bool { activeRenderBusyToken != nil }
    private func clearRenderBusy(token: Int? = nil) {
        if let token {
            if activeRenderBusyToken == token { activeRenderBusyToken = nil }
        } else {
            activeRenderBusyToken = nil
        }
    }
    private var followStatusPollToken: UInt64 = 0
    private var activeFollowStatusPollToken: UInt64?
    private var followStatusPollTimeoutWorkItem: DispatchWorkItem?
    private var suppressionSelectionProbeToken: UInt64 = 0
    private var activeSuppressionSelectionProbeToken: UInt64?
    private var suppressionSelectionProbeTimeoutWorkItem: DispatchWorkItem?
    private weak var activeSuppressionSelectionProbeWebView: WKWebView?
    private var waitingLinesProbeTokenCounter: UInt64 = 0
    private var activeWaitingLinesProbeToken: UInt64?
    private var waitingLinesProbeTimeoutWorkItem: DispatchWorkItem?
    private let waitingLinesPhysicalCapLock = NSLock()
    private var activePhysicalWaitingLinesProbes = 0
    private let maxPhysicalWaitingLinesProbes = 2
    private var followPollBusy: Bool { activeFollowStatusPollToken != nil }

    private func cancelSuppressionSelectionProbe() {
        suppressionSelectionProbeTimeoutWorkItem?.cancel()
        suppressionSelectionProbeTimeoutWorkItem = nil
        activeSuppressionSelectionProbeToken = nil
        activeSuppressionSelectionProbeWebView = nil
        suppressionSelectionProbeToken &+= 1
    }

    private func retireFollowPollingState() {
        followStatusPollTimeoutWorkItem?.cancel()
        followStatusPollTimeoutWorkItem = nil
        activeFollowStatusPollToken = nil
        followStatusPollToken &+= 1
        cancelSuppressionSelectionProbe()
        waitingLinesProbeTimeoutWorkItem?.cancel()
        waitingLinesProbeTimeoutWorkItem = nil
        activeWaitingLinesProbeToken = nil
        waitingLinesProbeTokenCounter &+= 1
    }
    private static let followExtensions: Set<String> = ["md", "mdx", "markdown", "mdown", "mkd", "mkdn", "mkdown", "mdwn", "rmd", "qmd", "mdoc", "mdc", "livemd"]
    private var followEligible: Bool {
        currentViewMode == .preview && currentPreviewMode == .expanded &&
            Self.followExtensions.contains(currentURL?.pathExtension.lowercased() ?? "")
    }
    private weak var followMenuItem: NSMenuItem?
    private weak var resumeMenuItem: NSMenuItem?
    private weak var stopMenuItem: NSMenuItem?
    private func updateFollowButton() {
        followButton?.isHidden = !followEligible
        let title: String
        switch followState.buttonLook { case .off: title = "Follow Changes"; case .following: title = "Stop Following"; case .paused: title = "Resume Following" }
        let tint: NSColor
        switch followState.buttonLook { case .off: tint = .labelColor; case .following: tint = .systemBlue; case .paused: tint = .systemOrange }
        followButton?.configure(systemName: FollowButtonIcon.systemName(for: followState.buttonLook), accessibilityDescription: NSLocalizedString(title, comment: "Follow toolbar"), tintColor: tint, toolTip: NSLocalizedString(title, comment: "Follow toolbar"))
        // The on state draws an accent-filled circle that ignores the tint, so a paused
        // Follow shows as an orange icon without the fill.
        followButton?.state = followState.buttonLook == .following ? .on : .off
        if followState.buttonLook == .paused { followButton?.image = FollowButtonIcon.paused(followButton?.image) }
        resumeMenuItem?.isHidden = followState.buttonLook != .paused
        stopMenuItem?.isHidden = !followState.enabled
        followMenuItem?.isHidden = followState.enabled
    }
    private var pendingResume: DispatchWorkItem?
    @objc private func toggleFollow() {
        guard followEligible else { updateFollowButton(); return }
        pendingResume?.cancel(); pendingResume = nil
        let event = NSApp.currentEvent
        let clicks = event?.type == .leftMouseUp || event?.type == .leftMouseDown ? max(1, event?.clickCount ?? 1) : 1
        switch followState.buttonClick(clickCount: clicks) {
        case .start: startFollowing()
        case .stop: if followState.enabled { userStopsFollowing() } else { updateFollowButton() }
        case .resume:
            // Wait out the double-click interval: a second click stops Follow instead.
            updateFollowButton()
            let resume = DispatchWorkItem { [weak self] in self?.pendingResume = nil; self?.resumeFollowing() }
            pendingResume = resume
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: resume)
        }
    }
    @objc private func resumeFollowing() {
        guard followEligible, followState.buttonLook == .paused else { return }
        startFollowing()
    }
    /// Q33-07: Dedicated idempotent start-or-resume recovery action for Follow notices so clicking
    /// "Follow Changes" while a restart is already active is harmless instead of toggling Follow off.
    private func startOrResumeFollowingFromRecovery() {
        guard followEligible else { updateFollowButton(); return }
        pendingResume?.cancel()
        pendingResume = nil
        if !followState.enabled {
            startFollowing()
        } else if followState.buttonLook == .paused {
            resumeFollowing()
        } else {
            removeFollowStatusNotices()
            updateFollowButton()
        }
    }
    /// A paused Follow keeps the view still, but still tells the reader that lines arrived.
    /// Allows at most ONE logical paused probe at a time, bounds it with a deadline, and caps
    /// physical metadata workers so a stalled volume never suppresses later waiting-line updates
    /// or piles up background threads (Q12-05, Q13-15).
    private func checkForWaitingLines() {
        guard followState.paused, !followState.linesWaiting, activeWaitingLinesProbeToken == nil, let url = currentURL else { return }
        waitingLinesPhysicalCapLock.lock()
        guard activePhysicalWaitingLinesProbes < maxPhysicalWaitingLinesProbes else {
            waitingLinesPhysicalCapLock.unlock()
            return
        }
        activePhysicalWaitingLinesProbes += 1
        waitingLinesPhysicalCapLock.unlock()

        let shown = previewRevision
        let session = followState.session
        let capturedDocGen = documentGeneration
        let knownOriginallySymlink = currentURLOriginallySymlink
        let metadataLookup = metadataLookupForTesting
        waitingLinesProbeTokenCounter &+= 1
        let probeToken = waitingLinesProbeTokenCounter
        activeWaitingLinesProbeToken = probeToken
        waitingLinesProbeTimeoutWorkItem?.cancel()
        let timeoutSeconds = waitingLinesProbeTimeoutForTesting ?? waitingLinesProbeTimeoutInterval
        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self, self.activeWaitingLinesProbeToken == probeToken else { return }
            self.waitingLinesProbeTimeoutWorkItem = nil
            self.activeWaitingLinesProbeToken = nil
            self.waitingLinesProbeTokenCounter &+= 1
        }
        waitingLinesProbeTimeoutWorkItem = timeoutItem
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, timeoutSeconds), execute: timeoutItem)

        let revisionProvider = waitingLinesRevisionProviderForTesting
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let latest: PreviewFileRevision?
            if let revisionProvider {
                latest = try? revisionProvider(url)
            } else {
                let rejectSymlink = self?.resolveRejectSymlinkOffMain(
                    knownOriginallySymlink: knownOriginallySymlink,
                    url: url,
                    capturedDocGen: capturedDocGen,
                    metadataLookup: metadataLookup
                ) ?? !(knownOriginallySymlink ?? false)
                latest = try? PreviewFileReader.revision(at: url, rejectSymlink: rejectSymlink)
            }
            if let self {
                self.waitingLinesPhysicalCapLock.lock()
                self.activePhysicalWaitingLinesProbes = max(0, self.activePhysicalWaitingLinesProbes - 1)
                self.waitingLinesPhysicalCapLock.unlock()
            }
            let changed = latest.map { $0 != shown } ?? false
            DispatchQueue.main.async {
                guard let self else { return }
                if self.activeWaitingLinesProbeToken == probeToken {
                    self.waitingLinesProbeTimeoutWorkItem?.cancel()
                    self.waitingLinesProbeTimeoutWorkItem = nil
                    self.activeWaitingLinesProbeToken = nil
                }
                guard changed, self.waitingLinesProbeTokenCounter == probeToken,
                      self.documentGeneration == capturedDocGen, self.currentURL == url,
                      self.previewRevision == shown, !self.isFileReadInFlight, !self.isRenderBusy,
                      self.followState.markLinesWaiting(in: session) else { return }
                self.webView?.evaluateJavaScript("window.quickLookFollowWaiting && window.quickLookFollowWaiting(true);", completionHandler: nil)
            }
        }
    }
    private func startFollowing() {
        pendingResume?.cancel()
        pendingResume = nil
        followSuspendedByStatusProbeFailure = false
        pendingFollowStatusNoticeResolution = true
        // Q33-07: Retire any stale suspended `follow-status` notice/button immediately as restart
        // begins; if the restarted session fails, a fresh recovery notice is mounted.
        removeFollowStatusNotices()
        retireFollowPollingState()
        followState.start()
        // A selection holds Follow updates; turning Follow on is a request to see the end now.
        webView?.evaluateJavaScript("window.getSelection() && window.getSelection().removeAllRanges();", completionHandler: nil)
        removeImageNotices()
        webView?.evaluateJavaScript("window.setQuickLookFollow && window.setQuickLookFollow(true);", completionHandler: nil)
        updateFollowButton()
        if initialPreparationInFlight {
            pendingFollowReloadAfterPrepare = true
            return
        }
        startPollingTimer()
        reloadFromDisk(force: true)
    }
    @objc private func stopFollowing() {
        stopFollowingInternal(preserveStatusProbeSuspension: false)
    }
    /// Restores reading-time collection for a retained, visible preview after an automatic or
    /// Follow-owned tail update is cancelled/paused before replacing the live page (Q28-09).
    private func restoreRetainedPageUsageReadinessIfEligible() {
        guard hasCommittedUsableRenderForCurrentDocument,
              !rendererNeedsReload,
              webView?.isHidden == false else { return }
        usageReady = true
        usage.restoreReadyForRetainedPage()
    }

    private func restoreCommittedDisplayStateAfterCancelledUpdate() {
        previewRevision = lastCommittedPreviewRevision
        lastTailSnapshot = lastCommittedTailSnapshot
        // R42 F-02: Drop any uncommitted retargeted canonical path and restore the committed
        // document path so switching modes immediately cannot commit retained text under a
        // cancelled Follow update's proposed path.
        pendingRenderCanonicalPath = nil
        if let committedPath = committedDocumentCanonicalPath {
            currentDocumentCanonicalPath = committedPath
        }
        pendingRenderCanonicalBaseDirectory = nil
        if let committedBase = committedDocumentCanonicalBaseDirectory {
            currentDocumentCanonicalBaseDirectory = committedBase
        }
        guard hasCommittedUsableRenderForCurrentDocument else { return }
        if let committedContent = lastCommittedPreviewContent {
            pendingMarkdown = committedContent
        }
        windowStartByte = displayedWindowStartByte
        windowOmitsLeadingContent = displayedWindowOmitsLeadingContent
        windowEndByte = displayedWindowEndByte
        windowStartLine = displayedWindowStartLine
        windowStartLineUnknown = displayedWindowStartLineUnknown
        windowObservedFileSize = displayedPreviewFileSize
        previewReadLimit = displayedReadLimit
        previewIsTruncated = displayedPreviewIsTruncated
        windowHasIncompleteTrailingSequence = displayedHasIncompleteTrailingSequence
        restoreRetainedPageUsageReadinessIfEligible()
    }

    private func stopFollowingInternal(preserveStatusProbeSuspension: Bool) {
        cancelPendingUnstableResample()
        pendingResume?.cancel()
        pendingResume = nil
        pendingFollowReloadAfterPrepare = false
        if !preserveStatusProbeSuspension {
            followSuspendedByStatusProbeFailure = false
        }
        retireFollowPollingState()
        followState.stop()
        // Immediately retire any in-flight Follow tail read so stopping Follow before renderer
        // readiness can never overwrite the head buffer with a late tail window (Q19-03), while
        // remembering its held physical slot so an immediate stop/restart transition waits for
        // release instead of synthesizing ETIMEDOUT (Q20-03).
        if let activeTailRead = activeReloadReadOwner, activeTailRead.isFollowTailRead {
            activeReloadReadOwner = nil
            // R59 Q-F02: Move the retired Follow tail read's physical slot into stalled quarantine
            // (preserving its per-path reservation until physical return) so stopping Follow on a
            // blocked syscall never strands active reload slots across unrelated documents.
            if let slotToken = activeTailRead.physicalSlotToken, let slotTracker = activeTailRead.physicalSlotTracker {
                slotTracker.markTimedOut(slotToken)
            }
            retiringPhysicalReadPathKeys[ObjectIdentifier(activeTailRead)] = activeTailRead.physicalPathKey
            activeTailRead.cancellation.cancel()
            _ = fileReadVersion.next()
            // R43 F-04: Detach any forced reload queued against this retired Follow tail read
            // and settle its callbacks promptly once with `.cancelled` so Stop Follow / suspension
            // never leaks the queued request onto the next read or leaves callers hanging.
            let queued = activeTailRead.takeQueuedForcedReload()
            activeTailRead.settle(.cancelled)
            for cb in queued.completions { cb(.cancelled) }
        }
        if pendingPhysicalSlotWaitIntent?.following == true {
            cancelRetiringPhysicalReadWait(outcome: .cancelled)
        }
        // R42 F-04: Clear Follow-owned coalesced reload intents (and ALL coalesced intents when
        // status-probe suspension pauses disk updates) so a retiring read cannot drain stale work.
        if preserveStatusProbeSuspension || coalescedReloadPendingForPath?.following == true {
            coalescedReloadPendingForPath = nil
        }
        // Q27-03, Q28-03: Retire ANY uncommitted Follow-owned tail render — both forced Start/Resume
        // tails and automatic polls, whether still analyzing images or already submitted to WebKit —
        // so stopping Follow cancels its deferred work and restores the committed window cleanly.
        if let pendingFollowAnalysis = activeFollowTailAnalysis {
            activeFollowTailAnalysis = nil
            cancelImageAnalysisTimeout(settlementOutcome: .cancelled)
            _ = renderVersion.next()
            clearRenderBusy(token: pendingFollowAnalysis.renderVersion)
            restoreCommittedDisplayStateAfterCancelledUpdate()
        }
        if let activeRender = activeRenderOwner, (activeRender.isAutomaticFollowTail || activeRender.followSession != nil) {
            let uncommitted = (stagedCommittedSnapshot?.renderVersion == activeRender.renderVersion)
                || (errorRegistry.hasStagedScope && errorRegistry.scope.uuidString != activeRender.stagedFeedbackGeneration)
                || !hasCommittedUsableRenderForCurrentDocument
            if uncommitted {
                let cancelGen = activeRender.stagedFeedbackGeneration
                let cancelScript = "window.cancelPendingRender && window.cancelPendingRender('\(cancelGen)');"
                if let runner = evalScriptRunnerForTesting {
                    runner(cancelScript) { _, _ in }
                } else {
                    webView?.evaluateJavaScript(cancelScript, completionHandler: nil)
                }
                activeRenderOwner = nil
                _ = renderVersion.next()
                clearRenderBusy(token: activeRender.renderVersion)
                discardStagedCandidate(generation: cancelGen, renderVersion: activeRender.renderVersion)
                restoreCommittedDisplayStateAfterCancelledUpdate()
                activeRender.settle(.cancelled)
            }
        }
        if pollingTimer != nil { startPollingTimer() }
        webView?.evaluateJavaScript("window.setQuickLookFollow && window.setQuickLookFollow(false);", completionHandler: nil)
        updateFollowButton()
    }
    /// Without Follow, a large file shows its beginning and the limit notice.
    @objc private func userStopsFollowing() {
        let wasFollowing = followState.enabled
        followSuspendedByStatusProbeFailure = false
        pendingFollowStatusNoticeResolution = false
        removeFollowStatusNotices()
        stopFollowing()
        if showsTailWindow || (wasFollowing && isWebViewLoaded) { reloadFromDisk(force: true) }
        else if previewHasUnreadableImages {
            updateTruncationNotice(previewIsTruncated, presentIncident: false)
            if showsImageWarning { showFailure(.images) }
        }
    }
    private func setupFollowButton() {
        let title = NSLocalizedString("Follow Changes", comment: "Follow toolbar")
        let button = CircularToolbarButton.make(systemName: "arrow.down.to.line", accessibilityDescription: title,
            tintColor: .labelColor, target: self, action: #selector(toggleFollow), toolTip: title)
        button.setButtonType(.pushOnPushOff)
        let menu = NSMenu()
        let follow = menu.addItem(withTitle: title, action: #selector(toggleFollow), keyEquivalent: "")
        follow.target = self; followMenuItem = follow
        let resume = menu.addItem(withTitle: NSLocalizedString("Resume Following", comment: "Follow toolbar"), action: #selector(resumeFollowing), keyEquivalent: "")
        resume.target = self; resumeMenuItem = resume
        let stop = menu.addItem(withTitle: NSLocalizedString("Stop Following", comment: "Follow toolbar"), action: #selector(userStopsFollowing), keyEquivalent: "")
        stop.target = self; stopMenuItem = stop; button.menu = menu
        view.addSubview(button); followButton = button
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            button.rightAnchor.constraint(equalTo: reloadButton.leftAnchor, constant: -8),
            button.widthAnchor.constraint(equalToConstant: 30), button.heightAnchor.constraint(equalToConstant: 30)
        ])
        updateFollowButton()
    }
    private var versionLabel: NSTextField!
    
    public override func loadView() {
        os_log("🔵 loadView called", log: logger, type: .debug)

        let screen = NSScreen.main ?? NSScreen.screens.first
        let screenFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)

        let width = screenFrame.width * 0.5
        let height = screenFrame.height * 0.8

        os_log("🔵 Setting preferred size to: %.0f x %.0f", log: logger, type: .debug, width, height)

        self.view = AppearanceKeepingView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        self.view.autoresizingMask = [.width, .height]

        logScreenEnvironment(context: "loadView-BEFORE")

        if Self.shouldClearInvalidPersistedSize(appearancePreferences.quickLookSize) {
            os_log("🔵 Auto-clearing invalid persisted size: %.0f x %.0f",
                   log: logger, type: .default,
                   appearancePreferences.quickLookSize?.width ?? 0,
                   appearancePreferences.quickLookSize?.height ?? 0)
            appearancePreferences.quickLookSize = nil
        }

        if let clampedSize = Self.clampPersistedSizeForRestore(appearancePreferences.quickLookSize) {
            let targetScreen = getTargetScreen()
            let constrainedSize = constrainSizeToScreen(clampedSize, screen: targetScreen)
            os_log("🔵 Restoring saved size: %.0f x %.0f (constrained to %.0f x %.0f)",
                   log: logger, type: .debug,
                   clampedSize.width, clampedSize.height,
                   constrainedSize.width, constrainedSize.height)
            self.preferredContentSize = NSSize(width: constrainedSize.width, height: constrainedSize.height)
        } else {
            os_log("🔵 Using default size (saved size was nil or too small)", log: logger, type: .debug)
            self.preferredContentSize = NSSize(width: width, height: height)
        }

            logScreenEnvironment(context: "loadView-AFTER")
    }

    private func installKeyDownMonitorIfNeeded() {
        guard keyDownEventMonitor == nil else { return }
        keyDownEventMonitor = eventMonitorInstaller(.keyDown) { [weak self] event in
            os_log("🔵 Local event monitor triggered", log: self?.logger ?? .default, type: .debug)
            guard let self else { return event }
            return self.handleMonitoredKeyDownEvent(event)
        }
        os_log("🔵 Registered local key event monitor", log: logger, type: .default)
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        
        os_log("🔵 viewDidLoad called", log: logger, type: .default)
        
        self.view.wantsLayer = true
        // Bind any document token created by a cold `preparePreviewOfFile` before the view loaded
        // so renderer feedback delivery-failure and tracking-pending overlays match immediately (Q26-07).
        if let token = currentNoticeDocumentToken {
            IncidentNotice.setDocumentToken(token, for: self.view)
        }
        applySelectedAppearanceToView()
        
        setupWindowResizeObservers()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(incidentNoticeVisibilityDidChange(_:)),
            name: IncidentNotice.didChangeVisibilityNotification,
            object: self.view
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(localPreferencesDidHydrate(_:)),
            name: AppearancePreference.localPreferencesHydratedNotification,
            object: appearancePreferences
        )
        installKeyDownMonitorIfNeeded()
        
        os_log("🔵 configuring WebView...", log: logger, type: .default)
        configureWebViewIfNeeded()

        setupThemeButton()
        setupSourceButton()
        setupSearchButton()
        setupHelpButton()
        setupZoomInButton()
        setupResetZoomButton()
        setupZoomOutButton()
        setupReloadButton()
        setupFollowButton()
        setupVersionLabel()
        
        startResizeTracking()
    }

    private func configureWebViewIfNeeded() {
        guard webView == nil else { return }
        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.processPool = WebRendererHost.sharedProcessPool
        
        let preferences = WKPreferences()
        webConfiguration.preferences = preferences
        
        if #available(macOS 11.0, *) {
            let pagePreferences = WKWebpagePreferences()
            pagePreferences.allowsContentJavaScript = true
            webConfiguration.defaultWebpagePreferences = pagePreferences
        }
        
        let userContentController = WKUserContentController()
        errorRegistry.onRecover = { [weak self] incident in
            guard let self, let url = self.currentURL else { return }
            // Retry inline module/renderer/source failures in-place instead of launching the host app (Q10-02, W10-21).
            if incident.reason == .moduleUnavailable || incident.kind == .renderer || incident.kind == .source {
                self.reloadFileManually()
                return
            }
            let capturedDocGen = self.documentGeneration
            let requiresLiveRecheck = self.requiresLiveSizeRecheckForHandoff
            // Apply the shared host size limit (`isObservedBeyondAppLimit`, plus unstable in-range
            // recheck) BEFORE attempting a reading handoff; for paused/waiting or status-probe-suspended
            // previews, always route through `launchReadingDocumentAfterLimitCheck` so shrunk files can
            // open in FluxMarkdown instead of being stuck on Finder (Q9-10, Q17-05, Q34-04, R42 F-10).
            if !requiresLiveRecheck,
               PreviewLimitNotice.recovery(for: incident.kind, followAvailable: false, isBeyondAppLimit: self.isObservedBeyondAppLimit) == .revealInFinder {
                self.fileRevealer(url)
                return
            }
            self.launchReadingDocumentAfterLimitCheck(
                url: url,
                capturedDocGen: capturedDocGen,
                incident: incident,
                kind: incident.kind,
                isLimitNotice: false,
                preferFinderOnLimit: true
            )
        }
        // Bind accepted renderer feedback handoffs to the preview document token and carry the
        // `unconfirmed` outcome flag through to the fallback overlay so delayed timeouts preserve
        // unconfirmed guidance and survive same-file refreshes (Q15-09, Q15-10, Q17-03).
        errorRegistry.onDeliveryFailure = { [weak self] draft, unconfirmed in
            guard let self, self.isViewLoaded, let expectedToken = self.currentNoticeDocumentToken else { return false }
            guard IncidentNotice.documentToken(for: self.view) == expectedToken else { return false }
            IncidentNotice.fallback(in: self.view, draft: draft, unconfirmed: unconfirmed)
            return true
        }
        // Surface the reply-tracking warning for renderer-owned inline error reports bound to
        // the originating document token (Q24-11).
        errorRegistry.onTrackingPending = { [weak self] draft in
            guard let self, self.isViewLoaded, let expectedToken = self.currentNoticeDocumentToken else { return }
            guard IncidentNotice.documentToken(for: self.view) == expectedToken else { return }
            IncidentNotice.trackingPendingWarning(in: self.view, draft: draft)
        }
        WebRendererHost.registerMessageHandlers(self, on: userContentController, names: WebRendererHost.quickLookMessageHandlers)
        webConfiguration.userContentController = userContentController
        
        let schemeHandler = LocalSchemeHandler()
        webConfiguration.setURLSchemeHandler(schemeHandler, forURLScheme: "local-md")
        localSchemeHandler = schemeHandler
        schemeHandler.onReadFailureWithGeneration = { [weak self] failedGeneration in
            guard let self, failedGeneration > 0 else { return }
            if failedGeneration == self.activeImageResourceGeneration {
                self.failedImageResourceGeneration = failedGeneration
                // Update the bottom notice label without reopening a dismissed size-limit incident,
                // and route the live image failure through `showFailure(.images)` so priority/queuing
                // behind any active size warning and dismissal checks work consistently (Q28-06).
                self.updateTruncationNotice(self.previewIsTruncated, presentIncident: false)
                if self.showsImageWarning {
                    self.showFailure(.images)
                }
            } else if let staged = self.stagedCommittedSnapshot, staged.imageResourceGeneration == failedGeneration {
                // Q29-05: Latch scheme failures arriving for a staged next-render image generation
                // before DOM commit so commit promotes the failure and surfaces native recovery.
                self.pendingStagedFailedImageResourceGeneration = failedGeneration
            }
        }

        if let rendererHandler = RendererBundleSchemeHandler(bundle: Bundle(for: type(of: self))) {
            webConfiguration.setURLSchemeHandler(rendererHandler, forURLScheme: RendererBundleSchemeHandler.scheme)
            rendererBundleSchemeHandler = rendererHandler
        } else {
            os_log("🔴 Renderer bundle handler could not locate index.html", log: logger, type: .error)
        }
        
        os_log("🔵 initializing InteractiveWebView instance...", log: logger, type: .default)
        let createdWebView = InteractiveWebView(frame: self.view.bounds, configuration: webConfiguration)
        createdWebView.appearancePreferences = appearancePreferences
        createdWebView.searchShortcutHandler = { [weak self] in self?.requestSearch() }
        createdWebView.copyAsMarkdownHandler = { [weak self] in self?.copySelectionAsMarkdown() }
        createdWebView.copyAsMarkdownEnabled = { [weak self] in self?.selectionCopyEnabled ?? false }
        createdWebView.autoresizingMask = [.width, .height]
        createdWebView.navigationDelegate = self
        if let firstSubview = self.view.subviews.first {
            self.view.addSubview(createdWebView, positioned: .below, relativeTo: firstSubview)
        } else {
            self.view.addSubview(createdWebView)
        }
        self.webView = createdWebView
        webViewEpoch += 1
        applySelectedAppearanceToView()
        
        os_log("🔵 WebView initialized and added to view", log: logger, type: .default)
        
        if rendererBundleSchemeHandler != nil {
            let url = RendererBundleSchemeHandler.rendererURL()
            loadNavigationGeneration &+= 1
            timedOutNavigationGeneration = nil
            let navGen = loadNavigationGeneration
            didReceiveHandshakeForCurrentLoad = false
            isWebViewLoaded = false
            isSearchReady = false
            activeRendererNavigation = createdWebView.load(URLRequest(url: url))
            // Start load + handshake deadline immediately on initial load so stalls before didFinish still recover (S5-04).
            startHandshakeTimeout(for: createdWebView, navigationGeneration: navGen)
            os_log("🔵 Loaded renderer via custom scheme: %{public}@", log: logger, type: .default, url.absoluteString)
        } else {
            showFailure(.rendererResources)
        }

        let doubleClickGesture = QuickLookDoubleClickGestureRecognizer(
            target: self,
            action: #selector(handleDoubleClick(_:))
        )
        doubleClickGesture.numberOfClicksRequired = 2
        doubleClickGesture.delaysPrimaryMouseButtonEvents = false
        createdWebView.addGestureRecognizer(doubleClickGesture)
        
        // Preserve pending zoom across WebContent rebuilds or initial preference restore; applied once rendererReady arrives (S5-07).
        let targetZoom = pendingZoomToApplyAfterHandshake ?? NativeMagnifyingWebView.initialReadingZoom(from: appearancePreferences)
        pendingZoomToApplyAfterHandshake = targetZoom
        createdWebView.adoptReadingZoom(targetZoom)
    }
    
    @objc func handleDoubleClick(_ gesture: NSClickGestureRecognizer) {
        os_log("🔵 Intercepted double click gesture", log: logger, type: .debug)
    }

    private func applyInitialBackgroundColor() {
        if currentThemeString() == "dark" {
            self.view.layer?.backgroundColor = NSColor(red: 0.051, green: 0.067, blue: 0.09, alpha: 1.0).cgColor
        } else {
            self.view.effectiveAppearance.performAsCurrentDrawingAppearance {
                self.view.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            }
        }
    }

    private func applySelectedAppearanceToView() {
        let mode = effectiveAppearanceMode
        let appearance: NSAppearance?
        if mode == .system {
            let appearanceName: NSAppearance.Name = currentThemeString() == "dark" ? .darkAqua : .aqua
            appearance = NSAppearance(named: appearanceName)
        } else {
            appearance = mode.nsAppearance
        }
        (self.view as? AppearanceKeepingView)?.selectedAppearance = appearance
        self.view.appearance = appearance
        self.webView?.appearance = appearance
        applyInitialBackgroundColor()
    }
    
    
    public override func viewDidLayout() {
        super.viewDidLayout()
        layoutTruncationNotice()
        
        let size = self.view.frame.size
        os_log("📊 [viewDidLayout] size=%.0fx%.0f trackingEnabled=%{public}@",
               log: logger, type: .default,
               size.width, size.height,
               isResizeTrackingEnabled ? "YES" : "NO")
        
        updatePreviewMode()
        
        guard isResizeTrackingEnabled else {
            os_log("📊 [viewDidLayout] SKIPPED - tracking disabled", log: logger, type: .default)
            return
        }

        if let window = view.window,
           !Self.shouldTrackWindowSize(
               styleMask: window.styleMask,
               isFullScreenTransitionInProgress: isFullScreenTransitionInProgress(for: window),
               windowFrame: window.frame,
               visibleScreenFrame: window.screen?.visibleFrame
           ) {
            return
        }
        
        guard size.width > 200 && size.height > 200 else {
            os_log("📊 [viewDidLayout] SKIPPED - size too small", log: logger, type: .default)
            return
        }
        
        self.currentSize = size
    }
    
    public override func viewWillAppear() {
        super.viewWillAppear()
        // Reinstall local keyboard monitor idempotently when a reused controller reappears (S5-14).
        installKeyDownMonitorIfNeeded()
        logScreenEnvironment(context: "viewWillAppear")
    }
    
    public override func viewDidAppear() {
        super.viewDidAppear()
        installKeyDownMonitorIfNeeded()
        selectionCopyHostVisible = true
        usage.setHostVisible(true)
        usage.attach(view, document: currentURL)
        if usageReady { usage.rendered() }
        logScreenEnvironment(context: "viewDidAppear")
        
        updatePreviewMode()
        // A scroll restored while Quick Look opens the preview can reach the page but not the
        // screen; clicks then land a line or two away from the text under the pointer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.webView?.evaluateJavaScript("window.resyncScrollPosition && window.resyncScrollPosition();", completionHandler: nil)
        }
        
    }
    
    private func updatePreviewMode() {
        let size = view.bounds.size
        let previousMode = currentPreviewMode
        currentPreviewMode = (size.width < Self.compactWidthThreshold || size.height < Self.compactHeightThreshold)
            ? .compact : .expanded
        
        if currentPreviewMode != previousMode {
            os_log("🔵 Preview mode changed: %{public}@ (%.0fx%.0f)", log: logger, type: .default,
                   currentPreviewMode == .expanded ? "expanded" : "compact", size.width, size.height)
            updateUIForPreviewMode()
            if isWebViewLoaded && pendingMarkdown != nil {
                renderCurrentMode()
            }
        }
    }
    
    private func updateUIForPreviewMode() {
        let isCompact = (currentPreviewMode == .compact)
        if isCompact { userStopsFollowing() }
        updateFollowButton()
        refreshLimitRecovery()
        
        themeButton?.isHidden = isCompact
        sourceButton?.isHidden = isCompact
        searchButton?.isHidden = isCompact
        helpButton?.isHidden = isCompact
        zoomInButton?.isHidden = isCompact
        zoomOutButton?.isHidden = isCompact
        resetZoomButton?.isHidden = isCompact
        reloadButton?.isHidden = isCompact
        versionLabel?.isHidden = isCompact
    }
    
    public override func viewWillDisappear() {
        super.viewWillDisappear()
        // Capture active Follow state and whether a usable preview is currently visible BEFORE
        // stopFollowing() / cleanupWebView() reset those flags so closing a short followed doc or
        // an unrendered/failed preview never overwrites a saved reading position (Q9-19, Q14-15).
        let wasFollowing = followState.enabled
        let hadVisibleCommittedRender = hasCommittedUsableRenderForCurrentDocument && (webView?.isHidden == false)
        let closingDocGen = documentGeneration
        let hadPendingLegacyScrollWorkItem = (pendingLegacyScrollWorkItem != nil)
        documentGeneration += 1
        currentNoticeDocumentToken = nil
        lastSubmittedRenderingPreferences = nil
        lastSubmittedRenderingDocGen = nil
        lastSubmittedRenderingPreferenceRevision = 0
        lastCommittedRenderingPreferences = nil
        lastCommittedRenderingDocGen = nil
        lastCommittedRenderingPreferenceRevision = 0
        fontSizeUpdateToken &+= 1
        inFlightFontSizeUpdate = nil
        fontSizeFallbackRetriedRevision = nil
        inFlightCapturedRenderingPreferences = nil
        inFlightCapturedRenderingDocGen = nil
        inFlightCapturedRenderingPreferenceRevision = 0
        lastReconciledNativePreferenceRevision = 0
        latestRefreshedPreferencesForDoc = nil
        pendingPreferenceReRenderNeeded = false
        for probe in activePhysicalSearchSizeProbes { probe.detachWaiter() }
        activePhysicalSearchSizeProbes.removeAll()
        for probe in activePhysicalReadingLimitProbes { probe.detachWaiter() }
        activePhysicalReadingLimitProbes.removeAll()
        activeReadingLimitRecheckToken = nil
        activeReadingLimitRecheckKey = nil
        activeReadingOpenToken &+= 1
        activeReadingOpenKey = nil
        lastCommittedPreviewRevision = nil
        lastCommittedTailSnapshot = nil
        suppressedDeferredRevision = nil
        suppressedDeferredBaselineRevision = nil
        dismissedDeferredRevision = nil
        suppressedDeferredPreferenceRevision = nil
        dismissedDeferredPreferenceRevision = nil
        activeFollowTailAnalysis = nil
        _ = errorRegistry.beginDocument()
        if isViewLoaded {
            IncidentNotice.setDocumentToken(nil, for: view)
        }
        finishPendingPrepare(CocoaError(.userCancelled))
        finishPendingManualReloads(outcome: .cancelled)
        stopFollowing()
        clearRenderBusy()
        cancelActiveRead()
        pendingSearchRequest = false
        pendingSearchRequestBoundToDocument = false
        retireFollowPollingState()
        activeSearchLaunchToken = nil
        searchLaunchToken &+= 1
        selectionCopyHostVisible = false
        usage.setHostVisible(false)
        usage.stop()
        usageReady = false
        prepareVersion.next()
        fileReadVersion.next()
        renderVersion.next()
        activeImageResourceGeneration = 0
        dismissedImageFailureGeneration = nil
        diagramExportBridge.cancelAll()
        localSchemeHandler?.invalidateResources()
        webView?.evaluateJavaScript("window.invalidateRender && window.invalidateRender();", completionHandler: nil)
        logScreenEnvironment(context: "viewWillDisappear")

        stopFileMonitoring()

        os_log("📊 [viewWillDisappear] trackingEnabled=%{public}@ didUserResize=%{public}@ currentSize=%{public}@",
               log: logger, type: .default,
               isResizeTrackingEnabled ? "YES" : "NO",
               didUserResizeSinceOpen ? "YES" : "NO",
               currentSize != nil ? "\(currentSize!.width)x\(currentSize!.height)" : "nil")

        let shouldPersistWindowSize = view.window.map {
            Self.shouldTrackWindowSize(
                styleMask: $0.styleMask,
                isFullScreenTransitionInProgress: isFullScreenTransitionInProgress(for: $0),
                windowFrame: $0.frame,
                visibleScreenFrame: $0.screen?.visibleFrame
            )
        } ?? false

        if shouldPersistWindowSize,
           didUserResizeSinceOpen,
           let size = self.lastUserResizedSize,
           Self.isSizeValidForPersistence(size) {
            os_log("📊 [viewWillDisappear] Saving final size after user resize: %.0fx%.0f", log: logger, type: .default, size.width, size.height)
            appearancePreferences.quickLookSize = size
        } else {
            os_log("📊 [viewWillDisappear] Skipping save - no user resize detected or size too small", log: logger, type: .default)
        }

        // An offset in a tail window, an active Follow session, or an unrendered/failed preview
        // means nothing for the beginning shown next time (Q8-03, Q9-19, Q14-15).
        // R42 F-11: For symbolic-link aliases, key legacy scroll storage strictly by the committed
        // canonical target path (never the literal symlink path) so retargeting `link.md` from
        // A to B cannot apply A's legacy scroll offset to B.
        let legacyScrollKey: String? = (currentURLOriginallySymlink == true)
            ? (committedDocumentCanonicalPath ?? currentDocumentCanonicalPath)
            : currentURL?.path
        // R62 Q-F06: Do not overwrite an unhydrated or still-pending legacy scroll offset with 0
        // when closing an untouched preview before local preferences or reading history settle.
        let canPersistLegacyScroll = (userInteractedReadingDocGen == closingDocGen)
            || (appearancePreferences.hasHydratedLocalScrollPositions
                && !ReadingJourneyStore.shared.isAwaitingInitialDiskHydration
                && legacyScrollFallbackResolvedDocGen == closingDocGen
                && !hadPendingLegacyScrollWorkItem)
        if let url = currentURL, let scrollKey = legacyScrollKey, hadVisibleCommittedRender, canPersistLegacyScroll, !showsTailWindow, !committedShowsTailWindow, !wasFollowing, !followState.enabled {
            let log = self.logger
            let preferences = self.appearancePreferences
            let saveGate = self.legacyScrollSaveGate
            let saveSeq = saveGate.beginSave()
            let evalJS: (String, @escaping (Any?, Error?) -> Void) -> Void = evalScriptRunnerForTesting
                ?? { [weak webView] js, cb in webView?.evaluateJavaScript(js, completionHandler: cb) }
            evalJS("window.scrollY || document.documentElement.scrollTop") { result, error in
                guard saveGate.isCurrent(saveSeq) else { return }
                if let scrollY = result as? Double, scrollY >= 0 {
                    preferences.setScrollPosition(for: scrollKey, value: scrollY)
                    // R56 P2-01: Flush debounced local scroll write immediately on disappearance so
                    // Quick Look extension teardown never drops the final scroll offset.
                    preferences.flushLocalPreferencesAsync(timeout: 0.5)
                    os_log("📊 [viewWillDisappear] Saved scroll position: %.0f for %{private}@",
                           log: log, type: .debug, scrollY, url.lastPathComponent)
                } else if let error = error {
                    let nsError = error as NSError
                    os_log("🔴 [viewWillDisappear] Failed to get scroll position (domain=%{public}@ code=%ld)",
                           log: log, type: .error, nsError.domain, nsError.code)
                }
            }
        } else {
            legacyScrollSaveGate.invalidate()
        }

        // R56 P2-01: Drain any debounced local Quick Look size/zoom/scroll writes immediately before
        // tearing down the preview controller so extension exit cannot discard the latest preferences.
        appearancePreferences.flushLocalPreferencesAsync(timeout: 0.5)
        
        os_log("📊 [viewWillDisappear] Disabling tracking NOW", log: logger, type: .debug)
        isResizeTrackingEnabled = false
        didUserResizeSinceOpen = false
        lastUserResizedSize = nil
        sawLiveResizeStartForWindow = nil
        fullScreenTransitionWindowID = nil
        if isViewLoaded {
            IncidentNotice.setBottomInset(0, for: view)
        }
        saveSizeWorkItem?.cancel()
        saveSizeWorkItem = nil
        resizeTrackingWorkItem?.cancel()
        resizeTrackingWorkItem = nil
        pendingResume?.cancel()
        pendingResume = nil
        toastPresenter.dismiss()
        activeSearchToastToken = nil
        needsInitialRenderForCurrentDocument = false
        if let keyDownEventMonitor {
            eventMonitorRemover(keyDownEventMonitor)
            self.keyDownEventMonitor = nil
        }
        
        cleanupWebView()
        cancelRetiringPhysicalReadWait(outcome: .cancelled)
        pendingDeferredImageIncident = nil
        stopSecurityScopedAccessIfNeeded()
    }
    
    private func cleanupWebView() {
        cancelHandshakeTimeout()
        timedOutNavigationGeneration = nil
        cancelRenderTimeout()
        retireFollowPollingState()
        didReceiveHandshakeForCurrentLoad = false
        isWebViewLoaded = false
        isSearchReady = false
        usageReady = false
        webViewEpoch += 1
        renderVersion.next()
        clearRenderBusy()
        cancelActiveRead()
        lastCommittedPreviewContent = nil
        lastCommittedWindowStartByte = 0
        lastCommittedWindowOmitsLeadingContent = false
        lastCommittedRenderingPreferences = nil
        lastCommittedRenderingDocGen = nil
        lastCommittedRenderingPreferenceRevision = 0
        hasCommittedUsableRenderForCurrentDocument = false
        needsInitialRenderForCurrentDocument = false
        lastReloadFailureOriginatedFromTail = false
        failedContentRevision = nil
        failedContentOriginatedFromTail = false
        stagedCommittedSnapshot = nil
        retireActiveSearchLaunchState()
        blockCopyBridge.reset()
        diagramExportBridge.cancelAll()
        localSchemeHandler?.invalidateResources()
        localSchemeHandler = nil
        rendererBundleSchemeHandler = nil
        guard let webView = webView else { return }
        
        os_log("🔵 Cleaning up WKWebView (PID: %d, WebView: %p)", log: logger, type: .debug, getpid(), webView)
        
        webView.stopLoading()
        webView.navigationDelegate = nil
        WebRendererHost.removeMessageHandlers(from: webView.configuration.userContentController, names: WebRendererHost.quickLookMessageHandlers)
        
        for recognizer in webView.gestureRecognizers where recognizer is NSClickGestureRecognizer {
            webView.removeGestureRecognizer(recognizer)
        }
        
        webView.removeFromSuperview()
        
        self.webView = nil
        
        os_log("🔵 WKWebView cleanup complete", log: logger, type: .debug)
    }
    
    deinit {
        os_log("🔵 PreviewViewController DEINIT called (PID: %d)", log: logger, type: .default, getpid())
        finishPendingPrepare(CocoaError(.userCancelled))
        finishPendingManualReloads(outcome: .cancelled)
        cancelRetiringPhysicalReadWait(outcome: .cancelled)
        if isViewLoaded {
            IncidentNotice.setBottomInset(0, for: view)
        }
        cleanupWebView()
        stopFileMonitoring()
        stopSecurityScopedAccessIfNeeded()
        if appearancePreferences.hasPendingLocalPreferenceWrites {
            appearancePreferences.flushLocalPreferencesAsync(timeout: 0.5)
        }
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        handshakeWorkItem?.cancel()
        saveSizeWorkItem?.cancel()
        resizeTrackingWorkItem?.cancel()
        if let keyDownEventMonitor {
            eventMonitorRemover(keyDownEventMonitor)
            self.keyDownEventMonitor = nil
        }
    }

    private func stopSecurityScopedAccessIfNeeded() {
        guard isSecurityScopedAccessActive, let url = securityScopedURL else {
            securityScopedURL = nil
            isSecurityScopedAccessActive = false
            return
        }

        url.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
        isSecurityScopedAccessActive = false
        os_log("🔵 Security-scoped resource access stopped", log: logger, type: .debug)
    }
    

    
    private var themeTrailingConstraint: NSLayoutConstraint?

    private func setupThemeButton() {
        let title = NSLocalizedString("Toggle Theme", comment: "Theme toggle tooltip")
        let button = CircularToolbarButton.make(
            systemName: "circle.lefthalf.filled",
            accessibilityDescription: title,
            tintColor: NSColor.labelColor,
            target: self,
            action: #selector(toggleTheme),
            toolTip: title
        )
        
        self.view.addSubview(button)
        self.themeButton = button
        
        let trailing = button.rightAnchor.constraint(equalTo: self.view.rightAnchor, constant: -10)
        themeTrailingConstraint = trailing
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: self.view.topAnchor, constant: 10),
            trailing,
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
        
        updateThemeButtonState()
    }
    
    @objc private func toggleTheme() {
        let current = effectiveAppearanceMode
        let newMode: AppearanceMode
        switch current {
        case .system: newMode = .light
        case .light:  newMode = .dark
        case .dark:   newMode = .system
        }
        
        // Keep Quick Look's toolbar toggle session-local instead of writing dirty keys
        // into the read-only shared preference store (S2-20).
        sessionThemeOverride = newMode
        // Q30-09: Update the registry's live appearance context for FUTURE incidents on this scope
        // while keeping already-recorded incidents completely immutable.
        errorRegistry.updateCurrentPreferredAppearanceMode(newMode.rawValue)
        applySelectedAppearanceToView()
        
        updateThemeButtonState()
        
        // 使用 updateTheme() 而非 renderPendingMarkdown()，避免 DOM 重建导致状态丢失（Bug 2）
        applyThemeToWebView()

        // R60 Q-F05: Returning to System mode always refreshes the off-main macOS interface style
        // so desktop theme changes that occurred while overridden apply immediately.
        if newMode == .system {
            appearancePreferences.refreshSystemInterfaceStyleAsync { [weak self] _ in
                guard let self, self.effectiveAppearanceMode == .system else { return }
                self.applySelectedAppearanceToView()
                self.applyThemeToWebView()
                self.updateThemeButtonState()
            }
        }
    }
    
    private func updateThemeButtonState() {
        let title = NSLocalizedString("Toggle Theme", comment: "Theme toggle tooltip")
        let mode = effectiveAppearanceMode
        let iconName: String
        let iconColor: NSColor
        switch mode {
        case .system:
            iconName = "circle.lefthalf.filled"
            iconColor = NSColor.labelColor
        case .light:
            iconName = "sun.max.fill"
            iconColor = NSColor.systemYellow
        case .dark:
            iconName = "moon.fill"
            iconColor = NSColor.labelColor
        }
        themeButton?.configure(
            systemName: iconName,
            accessibilityDescription: title,
            tintColor: iconColor,
            toolTip: title
        )
    }
    
    private func setupSourceButton() {
        let title = NSLocalizedString("Toggle Source View", comment: "Source view toggle tooltip")
        let button = CircularToolbarButton.make(
            systemName: "doc.text.fill",
            accessibilityDescription: title,
            tintColor: NSColor.labelColor,
            target: self,
            action: #selector(toggleViewMode),
            toolTip: title
        )
        
        self.view.addSubview(button)
        self.sourceButton = button
        
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: self.view.topAnchor, constant: 10),
            button.rightAnchor.constraint(equalTo: themeButton.leftAnchor, constant: -8),
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
        
        updateSourceButtonState()
    }
    
    @objc private func toggleViewMode() {
        // Leaving the end of a file shows its beginning, from the top.
        let leavingTail = showsTailWindow
        userStopsFollowing()
        guard webView != nil else { return }
        if leavingTail {
            scrollToTopAfterRender = true
        }
        let prevMode = self.currentViewMode
        self.currentViewMode = (self.currentViewMode == .preview) ? .source : .preview
        os_log("🔵 toggleViewMode: %{public}@ → %{public}@ isWebViewLoaded=%{public}@",
               log: self.logger, type: .default,
               prevMode == .preview ? "preview" : "source",
               self.currentViewMode == .preview ? "preview" : "source",
               self.isWebViewLoaded ? "true" : "false")
        self.updateSourceButtonState()
        self.updateFollowButton()

        // Retire any in-flight render busy token from the previous view mode.
        // Do NOT schedule a blind 100ms scrollY overwrite: the renderer's semantic reading
        // anchor (sourceLine/heading/block) restores the exact logical reading position (S5-03).
        self.clearRenderBusy()
        if self.isWebViewLoaded {
            self.renderCurrentMode()
            self.refreshLimitRecovery()
        } else {
            os_log("🔴 toggleViewMode: isWebViewLoaded=false, renderCurrentMode skipped! Mode toggled to %{public}@ but content NOT updated.",
                   log: self.logger, type: .error,
                   self.currentViewMode == .preview ? "preview" : "source")
        }
    }
    
    private func updateSourceButtonState() {
        let title = NSLocalizedString("Toggle Source View", comment: "Source view toggle tooltip")
        let iconName = (currentViewMode == .source) ? "eye.fill" : "doc.text.fill"
        let iconColor = (currentViewMode == .source) ? NSColor.systemBlue : NSColor.darkGray
        
        sourceButton?.configure(
            systemName: iconName,
            accessibilityDescription: title,
            tintColor: iconColor,
            toolTip: title
        )
    }

    func makeSearchButton() -> CircularToolbarButton {
        let title = NSLocalizedString("Search in FluxMarkdown", comment: "Quick Look search handoff button")
        let button = CircularToolbarButton.make(
            systemName: "magnifyingglass",
            accessibilityDescription: title,
            tintColor: NSColor.labelColor,
            target: self,
            action: #selector(showDocumentSearch),
            toolTip: title
        )
        button.keyEquivalent = "f"
        button.keyEquivalentModifierMask = .command
        button.keyEquivalentMatcher = QuickLookFindShortcut.matches
        button.setAccessibilityIdentifier(QuickLookShortcutIdentity.identifier(for: shortcutViewID))
        return button
    }

    private func setupSearchButton() {
        let button = makeSearchButton()
        view.addSubview(button)
        searchButton = button
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            button.rightAnchor.constraint(equalTo: sourceButton.leftAnchor, constant: -8),
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
    }

    @objc private func showDocumentSearch() {
        requestSearch()
    }

    private func setupHelpButton() {
        let title = NSLocalizedString("Show Help", comment: "Show help tooltip")
        let button = CircularToolbarButton.make(
            systemName: "questionmark.circle",
            accessibilityDescription: title,
            tintColor: NSColor.labelColor,
            target: self,
            action: #selector(toggleHelp),
            toolTip: title
        )

        self.view.addSubview(button)
        self.helpButton = button

        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: self.view.topAnchor, constant: 10),
            button.rightAnchor.constraint(equalTo: searchButton.leftAnchor, constant: -8),
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
    }

    @objc private func toggleHelp() {
        webView?.evaluateJavaScript("window.toggleHelp();", completionHandler: nil)
    }

    private func setupZoomInButton() {
        let title = NSLocalizedString("Zoom In", comment: "Zoom in tooltip")
        let button = CircularToolbarButton.make(
            systemName: "textformat.size.larger",
            accessibilityDescription: title,
            tintColor: NSColor.labelColor,
            target: self,
            action: #selector(zoomIn),
            toolTip: title
        )

        self.view.addSubview(button)
        self.zoomInButton = button

        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: self.view.topAnchor, constant: 10),
            button.rightAnchor.constraint(equalTo: helpButton.leftAnchor, constant: -8),
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
    }

    private func setupZoomOutButton() {
        let title = NSLocalizedString("Zoom Out", comment: "Zoom out tooltip")
        let button = CircularToolbarButton.make(
            systemName: "textformat.size.smaller",
            accessibilityDescription: title,
            tintColor: NSColor.labelColor,
            target: self,
            action: #selector(zoomOut),
            toolTip: title
        )

        self.view.addSubview(button)
        self.zoomOutButton = button

        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: self.view.topAnchor, constant: 10),
            button.rightAnchor.constraint(equalTo: resetZoomButton.leftAnchor, constant: -8),
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
    }

    private func setupResetZoomButton() {
        let title = NSLocalizedString("Reset Zoom (⌘0)", comment: "Reset zoom tooltip")
        let button = CircularToolbarButton.make(
            systemName: "arrow.uturn.backward",
            accessibilityDescription: title,
            tintColor: NSColor.labelColor,
            target: self,
            action: #selector(resetZoom),
            toolTip: title
        )

        self.view.addSubview(button)
        self.resetZoomButton = button

        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: self.view.topAnchor, constant: 10),
            button.rightAnchor.constraint(equalTo: zoomInButton.leftAnchor, constant: -8),
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
    }

    private func setupReloadButton() {
        let title = NSLocalizedString("Reload File (⌘R)", comment: "Reload file tooltip")
        let button = CircularToolbarButton.make(
            systemName: "arrow.clockwise",
            accessibilityDescription: title,
            tintColor: NSColor.labelColor,
            target: self,
            action: #selector(reloadFileManually),
            toolTip: title
        )

        self.view.addSubview(button)
        self.reloadButton = button

        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: self.view.topAnchor, constant: 10),
            button.rightAnchor.constraint(equalTo: zoomOutButton.leftAnchor, constant: -8),
            button.widthAnchor.constraint(equalToConstant: 30),
            button.heightAnchor.constraint(equalToConstant: 30)
        ])
    }

    private func refreshLocalizedToolbarLabels() {
        guard isViewLoaded else { return }
        if themeButton != nil { updateThemeButtonState() }
        if sourceButton != nil { updateSourceButtonState() }
        if followButton != nil {
            followMenuItem?.title = NSLocalizedString("Follow Changes", comment: "Follow toolbar")
            resumeMenuItem?.title = NSLocalizedString("Resume Following", comment: "Follow toolbar")
            stopMenuItem?.title = NSLocalizedString("Stop Following", comment: "Follow toolbar")
            updateFollowButton()
        }
        let buttonsAndTitles: [(CircularToolbarButton?, String, String)] = [
            (searchButton, "magnifyingglass", NSLocalizedString("Search in FluxMarkdown", comment: "Quick Look search handoff button")),
            (helpButton, "questionmark.circle", NSLocalizedString("Show Help", comment: "Show help tooltip")),
            (zoomInButton, "textformat.size.larger", NSLocalizedString("Zoom In", comment: "Zoom in tooltip")),
            (resetZoomButton, "arrow.uturn.backward", NSLocalizedString("Reset Zoom (⌘0)", comment: "Reset zoom tooltip")),
            (zoomOutButton, "textformat.size.smaller", NSLocalizedString("Zoom Out", comment: "Zoom out tooltip")),
            (reloadButton, "arrow.clockwise", NSLocalizedString("Reload File (⌘R)", comment: "Reload file tooltip")),
        ]
        for (button, icon, title) in buttonsAndTitles {
            button?.configure(systemName: icon, accessibilityDescription: title, tintColor: NSColor.labelColor, toolTip: title)
        }
        for notice in view.subviews.compactMap({ $0 as? IncidentNotice }) {
            notice.refreshLocalization()
        }
        usage.refreshLocalization()
        if let truncationNotice, !truncationNotice.isHidden {
            updateTruncationNotice(previewIsTruncated, presentIncident: false)
        }
    }

    private func currentFeedbackWindowMetadata(
        url: URL?,
        windowOmitsLeadingContent: Bool,
        windowEndByte: UInt64,
        observedFileSize: UInt64,
        isTruncated: Bool,
        hasIncompleteTrailingSequence: Bool,
        startLineUnknown: Bool
    ) -> (format: FeedbackDocumentFormat, scope: FeedbackPreviewWindowScope, startLineUnknown: Bool) {
        let format = FeedbackDocumentFormat.infer(from: url)
        // Classify a non-omitting leading capture as a leading excerpt (`.head`) whenever its decoded
        // end falls short of the observed file size or an incomplete trailing scalar was trimmed, so
        // partial Follow captures are never mislabeled as the full document while BOM-only offsets
        // are never mislabeled as `.tail` (Q26-11, R60 Q-F06).
        let isPartialLeadingCapture = isTruncated
            || hasIncompleteTrailingSequence
            || windowEndByte < observedFileSize
        let scope: FeedbackPreviewWindowScope = windowOmitsLeadingContent
            ? .tail
            : (isPartialLeadingCapture ? .head : .full)
        return (format: format, scope: scope, startLineUnknown: startLineUnknown)
    }
    
    private func setupVersionLabel() {
        let version = DisplayVersion.text(in: Bundle(for: type(of: self))) ?? ""
        guard !version.isEmpty else { return }

        let label = NSTextField(labelWithString: "v\(version)")
        label.font = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        label.textColor = NSColor.secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false

        self.view.addSubview(label)
        self.versionLabel = label

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: zoomOutButton.bottomAnchor, constant: 8),
            label.rightAnchor.constraint(equalTo: self.view.rightAnchor, constant: -72)
        ])
    }

    static func resolvedTheme(
        mode: AppearanceMode,
        systemInterfaceStyle: String?
    ) -> String {
        switch mode {
        case .light:
            return "light"
        case .dark:
            return "dark"
        case .system:
            return systemInterfaceStyle?.caseInsensitiveCompare("dark") == .orderedSame
                ? "dark"
                : "light"
        }
    }

    /// Resolve System from the cached off-main global macOS preference, never blocking the main
    /// thread on synchronous `UserDefaults.standard` I/O (R54 Q-02).
    private func currentThemeString() -> String {
        Self.resolvedTheme(
            mode: effectiveAppearanceMode,
            systemInterfaceStyle: appearancePreferences.cachedSystemInterfaceStyle
        )
    }

    private var appliedReadingSnapshotDocGen: Int = -1
    private var pendingDeferredReadingRestoreDocGen: Int = -1
    private var userInteractedReadingDocGen: Int = -1
    private var legacyScrollFallbackResolvedDocGen: Int = -1
    private var renderStartUserZoomRevisionForReading: UInt64 = 0
    private var pendingLegacyScrollWorkItem: DispatchWorkItem?
    internal var readingRestoreAppliedForTesting: ((ReadingSnapshot) -> Void)?
    internal var legacyScrollAppliedForTesting: ((Double) -> Void)?
    internal var systemAppearanceReappliedThemeForTesting: ((String) -> Void)?

    private func cancelPendingLegacyScrollFallback() {
        pendingLegacyScrollWorkItem?.cancel()
        pendingLegacyScrollWorkItem = nil
    }

    private func legacyScrollLookupKey(canonicalPath: String?) -> String? {
        guard let url = currentURL else { return nil }
        // R42 F-11: Key legacy scroll restoration by committed canonical path for symlink aliases
        // so retargeting `link.md` from A to B never restores A's offset.
        if currentURLOriginallySymlink == true {
            return canonicalPath ?? committedDocumentCanonicalPath ?? currentDocumentCanonicalPath
        }
        return url.path
    }

    private func hasPendingLegacyScrollFallback(forCanonicalPath canonicalPath: String?, docGen: Int) -> Bool {
        guard !followState.enabled,
              !showsTailWindow,
              !committedShowsTailWindow,
              !scrollToTopAfterRender,
              appliedReadingSnapshotDocGen != docGen,
              userInteractedReadingDocGen != docGen,
              legacyScrollFallbackResolvedDocGen != docGen else {
            return false
        }
        if pendingLegacyScrollWorkItem != nil {
            return true
        }
        // R62 Q-F02 & Q-F06: Suppress automatic top-of-page saves until both ReadingJourney
        // disk hydration and deferred local scroll defaults settle.
        if ReadingJourneyStore.shared.isAwaitingInitialDiskHydration
            || !appearancePreferences.hasHydratedLocalScrollPositions {
            return true
        }
        guard let key = legacyScrollLookupKey(canonicalPath: canonicalPath),
              let savedY = appearancePreferences.getScrollPosition(for: key),
              savedY > 0 else {
            return false
        }
        let existingSnapshot = canonicalPath.flatMap { ReadingJourneyStore.shared.state(canonicalPath: $0) }
        return existingSnapshot == nil
    }

    internal var localHydrationReappliedThemeForTesting: ((String) -> Void)?

    /// R57 F-02: Re-applies deferred local Quick Look preferences (saved window size, zoom level,
    /// and macOS system appearance) once off-main `UserDefaults` hydration finishes, strictly
    /// preserving any user resize, zoom, or explicit session theme override performed beforehand.
    @objc internal func localPreferencesDidHydrate(_ notification: Notification) {
        if effectiveAppearanceMode == .system {
            if isViewLoaded {
                applySelectedAppearanceToView()
            }
            let hydratedTheme = currentThemeString()
            if let hook = localHydrationReappliedThemeForTesting {
                hook(hydratedTheme)
            } else if isWebViewLoaded {
                applyThemeToWebView()
            }
        }

        if !didUserResizeSinceOpen {
            if Self.shouldClearInvalidPersistedSize(appearancePreferences.quickLookSize) {
                appearancePreferences.quickLookSize = nil
            } else if let clampedSize = Self.clampPersistedSizeForRestore(appearancePreferences.quickLookSize) {
                let targetScreen = getTargetScreen()
                let constrainedSize = constrainSizeToScreen(clampedSize, screen: targetScreen)
                preferredContentSize = NSSize(width: constrainedSize.width, height: constrainedSize.height)
            }
        }

        if let activeWebView = webView,
           activeWebView.userZoomRevision == renderStartUserZoomRevisionForReading,
           appliedReadingSnapshotDocGen != documentGeneration {
            let savedZoom = NativeMagnifyingWebView.initialReadingZoom(from: appearancePreferences)
            if abs(activeWebView.readingZoom - savedZoom) > 0.001 {
                if isWebViewLoaded {
                    pendingZoomToApplyAfterHandshake = nil
                    // R61 Q-F02: Apply hydrated global zoom through the non-interactive restore
                    // path so `userZoomRevision` does not advance and disqualify a document's
                    // deferred ReadingJourney snapshot arriving afterwards.
                    activeWebView.applyHydratedGlobalZoom(savedZoom)
                } else {
                    pendingZoomToApplyAfterHandshake = savedZoom
                    activeWebView.adoptReadingZoom(savedZoom)
                }
            }
        }

        // R62 Q-F06: Once deferred local scroll positions hydrate on an untouched committed render,
        // re-evaluate initial legacy scroll restoration cleanly.
        if isWebViewLoaded,
           hasCommittedUsableRenderForCurrentDocument,
           let activeWebView = webView {
            resolveInitialReadingPositionAfterCommit(
                forDocGen: documentGeneration,
                renderVersion: renderVersion.current,
                url: currentURL,
                canonicalPath: committedDocumentCanonicalPath ?? currentDocumentCanonicalPath,
                webView: activeWebView,
                feedbackGeneration: errorRegistry.scope.uuidString
            )
        }
    }

    @objc private func readingJourneyDidChange(_ notification: Notification) {
        // R54 Q-03, R60 Q-F01 & R62 Q-F02: If deferred ReadingJourneyStore hydration finishes during
        // preparation (before DOM commit), remember the pending restore so it applies right as the
        // render commits; if already committed, restore semantic state first, or fall back to legacy
        // scroll once disk hydration settles with no semantic snapshot for this path.
        guard !showsTailWindow,
              !followState.enabled,
              appliedReadingSnapshotDocGen != documentGeneration,
              userInteractedReadingDocGen != documentGeneration else {
            return
        }
        guard isWebViewLoaded, hasCommittedUsableRenderForCurrentDocument else {
            pendingDeferredReadingRestoreDocGen = documentGeneration
            return
        }
        applyDeferredReadingSnapshotIfEligible()
        if appliedReadingSnapshotDocGen != documentGeneration,
           !ReadingJourneyStore.shared.isAwaitingInitialDiskHydration,
           let activeWebView = webView {
            resolveInitialReadingPositionAfterCommit(
                forDocGen: documentGeneration,
                renderVersion: renderVersion.current,
                url: currentURL,
                canonicalPath: committedDocumentCanonicalPath ?? currentDocumentCanonicalPath,
                webView: activeWebView,
                feedbackGeneration: errorRegistry.scope.uuidString
            )
        }
    }

    private func applyDeferredReadingSnapshotIfEligible() {
        guard isWebViewLoaded,
              hasCommittedUsableRenderForCurrentDocument,
              !showsTailWindow,
              !committedShowsTailWindow,
              !followState.enabled,
              appliedReadingSnapshotDocGen != documentGeneration,
              userInteractedReadingDocGen != documentGeneration,
              let activeWebView = webView,
              activeWebView.userZoomRevision == renderStartUserZoomRevisionForReading,
              let path = committedDocumentCanonicalPath ?? currentDocumentCanonicalPath,
              let snapshot = ReadingJourneyStore.shared.state(canonicalPath: path) else {
            return
        }
        cancelPendingLegacyScrollFallback()
        appliedReadingSnapshotDocGen = documentGeneration
        legacyScrollFallbackResolvedDocGen = documentGeneration
        pendingDeferredReadingRestoreDocGen = -1
        let capturedZoomRev = renderStartUserZoomRevisionForReading
        if let hook = readingRestoreAppliedForTesting {
            hook(snapshot)
        } else {
            activeWebView.callAsyncJavaScript(
                "window.closeDiagramFocus?.();window.restoreReadingState?.(state)",
                arguments: ["state": snapshot.object],
                in: nil,
                in: .page,
                completionHandler: nil
            )
            activeWebView.adoptRenderSnapshotZoom(CGFloat(snapshot.zoom), capturedUserZoomRevision: capturedZoomRev)
        }
    }

    /// R62 Q-F02, Q-F05, Q-F06 & Q-F07: Shared initial-position and legacy-scroll resolver invoked
    /// on BOTH Preview and Source commits and on deferred store hydration. Waits for both
    /// ReadingJourney disk hydration and local scroll-defaults hydration, then restores via the
    /// renderer's generation- and interaction-guarded `restoreLegacyScrollOffset` so programmatic
    /// legacy jumps stay automatic and never undo an early real user scroll.
    private func resolveInitialReadingPositionAfterCommit(
        forDocGen capturedDocGen: Int,
        renderVersion capturedRenderVersion: Int,
        url capturedURL: URL?,
        canonicalPath resolvedCanonicalPath: String?,
        webView currentWebView: WKWebView,
        feedbackGeneration: String
    ) {
        guard self.webView === currentWebView,
              self.documentGeneration == capturedDocGen,
              self.renderVersion.isCurrent(capturedRenderVersion),
              self.currentURL == capturedURL else {
            return
        }
        cancelPendingLegacyScrollFallback()
        if scrollToTopAfterRender {
            scrollToTopAfterRender = false
            legacyScrollFallbackResolvedDocGen = capturedDocGen
            currentWebView.callAsyncJavaScript(
                "if (typeof window.restoreLegacyScrollOffset === 'function') { window.restoreLegacyScrollOffset(0, gen, { force: true }); } else { window.scrollTo({ top: 0, behavior: 'auto' }); }",
                arguments: ["gen": feedbackGeneration],
                in: nil,
                in: .page,
                completionHandler: nil
            )
            return
        }
        guard !followState.enabled,
              !showsTailWindow,
              !committedShowsTailWindow,
              appliedReadingSnapshotDocGen != capturedDocGen,
              userInteractedReadingDocGen != capturedDocGen,
              legacyScrollFallbackResolvedDocGen != capturedDocGen else {
            return
        }
        let effectivePath = resolvedCanonicalPath ?? committedDocumentCanonicalPath ?? currentDocumentCanonicalPath
        // Q-F02: Wait for ReadingJourney disk hydration before falling back to legacy scroll offsets.
        if ReadingJourneyStore.shared.isAwaitingInitialDiskHydration {
            pendingDeferredReadingRestoreDocGen = capturedDocGen
            return
        }
        if let effectivePath, ReadingJourneyStore.shared.state(canonicalPath: effectivePath) != nil {
            applyDeferredReadingSnapshotIfEligible()
            return
        }
        // Q-F06: Wait for deferred local scroll defaults to hydrate before treating empty cache as absence.
        if !appearancePreferences.hasHydratedLocalScrollPositions {
            return
        }
        guard let url = currentURL,
              let legacyScrollKey = legacyScrollLookupKey(canonicalPath: effectivePath),
              let savedScrollY = appearancePreferences.getScrollPosition(for: legacyScrollKey),
              savedScrollY > 0 else {
            legacyScrollFallbackResolvedDocGen = capturedDocGen
            return
        }
        let work = DispatchWorkItem { [weak self, weak currentWebView] in
            guard let self else { return }
            self.pendingLegacyScrollWorkItem = nil
            guard let currentWebView, self.webView === currentWebView,
                  self.documentGeneration == capturedDocGen,
                  self.renderVersion.isCurrent(capturedRenderVersion),
                  self.currentURL == capturedURL,
                  !self.followState.enabled,
                  !self.showsTailWindow,
                  !self.committedShowsTailWindow,
                  self.appliedReadingSnapshotDocGen != capturedDocGen,
                  self.userInteractedReadingDocGen != capturedDocGen,
                  !ReadingJourneyStore.shared.isAwaitingInitialDiskHydration,
                  ((resolvedCanonicalPath ?? self.committedDocumentCanonicalPath ?? self.currentDocumentCanonicalPath).flatMap { ReadingJourneyStore.shared.state(canonicalPath: $0) } == nil) else { return }
            self.legacyScrollFallbackResolvedDocGen = capturedDocGen
            if let hook = self.legacyScrollAppliedForTesting {
                hook(savedScrollY)
                return
            }
            currentWebView.callAsyncJavaScript(
                "if (typeof window.restoreLegacyScrollOffset === 'function') { return window.restoreLegacyScrollOffset(offset, gen); } window.scrollTo({ top: offset, behavior: 'auto' }); return { applied: true, skippedUserInput: false };",
                arguments: ["offset": savedScrollY, "gen": feedbackGeneration],
                in: nil,
                in: .page
            ) { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .success(let value):
                    if let dict = value as? [String: Any], (dict["skippedUserInput"] as? Bool) == true {
                        if self.documentGeneration == capturedDocGen {
                            self.userInteractedReadingDocGen = capturedDocGen
                        }
                        return
                    }
                    os_log("📊 [resolveInitialReadingPositionAfterCommit] Restored scroll position: %.0f for %{private}@",
                           log: self.logger, type: .debug, savedScrollY, url.lastPathComponent)
                case .failure(let error):
                    let nsError = error as NSError
                    os_log("🔴 [resolveInitialReadingPositionAfterCommit] Failed to restore scroll position (domain=%{public}@ code=%ld)",
                           log: self.logger, type: .error, nsError.domain, nsError.code)
                }
            }
        }
        pendingLegacyScrollWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    /// 调用 JS window.updateTheme()，不重新渲染文档（避免 DOM 重建）
    private func applyThemeToWebView() {
        guard isWebViewLoaded else { return }
        let theme = currentThemeString()
        let js = """
        if (typeof window.updateTheme === 'function') {
            window.updateTheme('\(theme)');
        }
        """
        webView?.evaluateJavaScript(js) { [weak self] _, error in
            if let error = error, let logger = self?.logger {
                let nsError = error as NSError
                os_log("🔴 updateTheme JS error (domain=%{public}@ code=%ld)", log: logger, type: .error, nsError.domain, nsError.code)
            }
        }
    }

    private func reconcileNativePreferenceLabelsIfNeeded(from snapshot: [String: Any], revision: UInt64) {
        guard revision > lastReconciledNativePreferenceRevision else { return }
        lastReconciledNativePreferenceRevision = revision
        // Q31-12: Apply accepted cached appearance mode into `appearancePreferences` (read-only)
        // before refreshing the view and WebKit so a cold read completing after timeout updates theme
        // while still preserving any session-local `sessionThemeOverride`.
        _ = appearancePreferences.applyCachedSnapshot(snapshot)
        // Q33-09: Keep `errorRegistry`'s live appearance override aligned with the accepted
        // effective appearance mode (preserving any local toolbar toggle and leaving existing
        // already-recorded incidents completely immutable).
        errorRegistry.updateCurrentPreferredAppearanceMode(effectiveAppearanceMode.rawValue)
        LocalizationManager.apply(languageCode: AppearancePreference.validatedUILanguage(snapshot["uiLanguage"] as? String))
        if isViewLoaded {
            applySelectedAppearanceToView()
            refreshLocalizedToolbarLabels()
            if isWebViewLoaded {
                applyThemeToWebView()
            }
        }
    }

    /// Reconciles late off-main preference refreshes against BOTH already-submitted AND
    /// still-analyzing in-flight renders using monotonic snapshot revisions so a late disk read
    /// that settled after a timeout can never trigger an endless render loop (Q24-05, Q25-03, Q26-01).
    private func reconcileRefreshedPreferences(
        _ refreshedPrefs: [String: Any],
        revision refreshedRev: UInt64,
        forDocGen capturedDocGen: Int,
        allowRetryAtCurrentRevision: Bool = false
    ) {
        guard self.documentGeneration == capturedDocGen else { return }
        if let existing = self.latestRefreshedPreferencesForDoc,
           existing.docGen == capturedDocGen,
           refreshedRev < existing.revision {
            return
        }
        self.latestRefreshedPreferencesForDoc = (docGen: capturedDocGen, revision: refreshedRev, prefs: refreshedPrefs)
        self.reconcileNativePreferenceLabelsIfNeeded(from: refreshedPrefs, revision: refreshedRev)
        guard self.isWebViewLoaded, self.pendingMarkdown != nil else {
            return
        }
        let baseline: (prefs: WebRendererHost.RenderingPreferences, revision: UInt64)?
        if self.lastSubmittedRenderingDocGen == capturedDocGen, let submitted = self.lastSubmittedRenderingPreferences {
            baseline = (submitted, self.lastSubmittedRenderingPreferenceRevision)
        } else if self.inFlightCapturedRenderingDocGen == capturedDocGen,
                  self.isRenderBusy,
                  let inFlight = self.inFlightCapturedRenderingPreferences {
            baseline = (inFlight, self.inFlightCapturedRenderingPreferenceRevision)
        } else {
            baseline = nil
        }
        let blockedDeferredPrefRev = max(
            self.suppressedDeferredPreferenceRevision ?? 0,
            self.dismissedDeferredPreferenceRevision ?? 0
        )
        guard let baseline else { return }
        if allowRetryAtCurrentRevision {
            guard refreshedRev >= baseline.revision, refreshedRev > blockedDeferredPrefRev else { return }
        } else {
            guard refreshedRev > max(baseline.revision, blockedDeferredPrefRev) else { return }
        }
        let submitted = baseline.prefs
        let refreshedBaseFont = AppearancePreference.validatedBaseFontSize(refreshedPrefs["baseFontSize"])
        let refreshedFinderFont = AppearancePreference.validatedFinderPaneFontSize(refreshedPrefs["finderPaneFontSize"])
        let refreshedFontSize: Double = (self.currentPreviewMode == .compact) ? refreshedFinderFont : refreshedBaseFont
        let refreshedRendering = WebRendererHost.RenderingPreferences(fromSnapshot: refreshedPrefs, fontSizeOverride: refreshedFontSize)
        // Q30-08: When a fast font-size reversal (e.g. 14 -> 18 -> 14) arrives while an in-flight
        // JS `setFontSize(18)` is still outstanding, do NOT short-circuit on `refreshedRendering == submitted`:
        // supersede the stale token and push the reverted font size to JS!
        let reversesInFlightFontUpdate = refreshedRendering == submitted
            && self.inFlightFontSizeUpdate?.docGen == capturedDocGen
            && self.inFlightFontSizeUpdate?.fontSize != refreshedRendering.fontSize
        if refreshedRendering == submitted && !reversesInFlightFontUpdate {
            if self.lastSubmittedRenderingDocGen == capturedDocGen {
                self.lastSubmittedRenderingPreferenceRevision = max(self.lastSubmittedRenderingPreferenceRevision, refreshedRev)
            }
            if self.lastCommittedRenderingDocGen == capturedDocGen,
               self.lastCommittedRenderingPreferences == refreshedRendering {
                self.lastCommittedRenderingPreferenceRevision = max(self.lastCommittedRenderingPreferenceRevision, refreshedRev)
                if let supPrefRev = self.suppressedDeferredPreferenceRevision, refreshedRev >= supPrefRev {
                    self.suppressedDeferredPreferenceRevision = nil
                    self.dismissedDeferredPreferenceRevision = nil
                    if self.suppressedDeferredRevision == nil {
                        for notice in self.view.subviews.compactMap({ $0 as? IncidentNotice })
                            where !notice.isFallbackOverlay && notice.incidentForTesting.stage == "selection-deferred" {
                            notice.removeFromSuperview()
                        }
                    }
                }
            }
            return
        }

        let displayedBaseline = self.lastCommittedRenderingDocGen == capturedDocGen
            ? (self.lastCommittedRenderingPreferences ?? submitted)
            : submitted
        if (refreshedRendering.differsOnlyInFontSize(from: displayedBaseline) || reversesInFlightFontUpdate),
           self.hasCommittedUsableRenderForCurrentDocument,
           !self.isRenderBusy,
           self.lastSubmittedRenderingDocGen == capturedDocGen {
            // Q29-12: Wait for explicit JS success before advancing `lastSubmittedRenderingPreferences`
            // and revision; coalesce duplicate in-flight polls for the same target font/revision,
            // ignore stale replies after a newer font change, and schedule one bounded full render
            // fallback on failure.
            if let inFlight = self.inFlightFontSizeUpdate,
               inFlight.docGen == capturedDocGen,
               inFlight.fontSize == refreshedRendering.fontSize,
               inFlight.revision >= refreshedRev {
                return
            }
            self.fontSizeUpdateToken &+= 1
            let updateToken = self.fontSizeUpdateToken
            self.inFlightFontSizeUpdate = (docGen: capturedDocGen, fontSize: refreshedRendering.fontSize, revision: refreshedRev)
            let fontScript = "(typeof window.setFontSize === 'function' ? (window.setFontSize(\(refreshedRendering.fontSize)) !== false) : false);"
            let finishFontUpdate: (Any?, Error?) -> Void = { [weak self] value, error in
                DispatchQueue.main.async {
                    guard let self,
                          self.documentGeneration == capturedDocGen,
                          self.lastSubmittedRenderingDocGen == capturedDocGen,
                          self.fontSizeUpdateToken == updateToken else { return }
                    self.inFlightFontSizeUpdate = nil
                    let applied: Bool = (error == nil) && (
                        (value as? Bool) == true
                        || ((value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false)
                    )
                    if applied {
                        self.lastSubmittedRenderingPreferences = refreshedRendering
                        self.lastSubmittedRenderingPreferenceRevision = max(self.lastSubmittedRenderingPreferenceRevision, refreshedRev)
                        if self.lastCommittedRenderingDocGen == capturedDocGen {
                            self.lastCommittedRenderingPreferences = refreshedRendering
                            self.lastCommittedRenderingPreferenceRevision = max(self.lastCommittedRenderingPreferenceRevision, refreshedRev)
                        }
                        self.fontSizeFallbackRetriedRevision = nil
                        // Q31-13: Record confirmed in-place font update on the active scope for FUTURE
                        // incidents while keeping already-recorded incidents completely immutable.
                        self.errorRegistry.updateCurrentFontSize(
                            refreshedRendering.fontSize,
                            isCompact: self.currentPreviewMode == .compact
                        )
                    } else if self.fontSizeFallbackRetriedRevision != refreshedRev {
                        self.fontSizeFallbackRetriedRevision = refreshedRev
                        let isPausedOrWaitingFollow = self.followState.enabled && (self.followState.paused || self.followState.linesWaiting)
                        if self.isRenderBusy || isPausedOrWaitingFollow {
                            self.pendingPreferenceReRenderNeeded = true
                        } else {
                            self.pendingPreferenceReRenderNeeded = false
                            self.renderCurrentMode(force: false)
                        }
                    }
                }
            }
            if let runner = evalScriptRunnerForTesting {
                runner(fontScript, finishFontUpdate)
            } else {
                self.webView?.evaluateJavaScript(fontScript, completionHandler: finishFontUpdate)
            }
            return
        }

        let isPausedOrWaitingFollow = self.followState.enabled && (self.followState.paused || self.followState.linesWaiting)
        if self.isRenderBusy || isPausedOrWaitingFollow {
            self.pendingPreferenceReRenderNeeded = true
        } else {
            self.pendingPreferenceReRenderNeeded = false
            self.renderCurrentMode(force: false)
        }
    }

    /// Compares the in-memory shared preference cache revision against the last submitted revision
    /// for the current document so a disk refresh that settled after its initial timeout still
    /// reaches an unchanged page once without triggering repeated renders (Q28-07).
    @discardableResult
    private func reconcileCachedPreferencesIfNeeded() -> Bool {
        guard isWebViewLoaded, pendingMarkdown != nil, !isRenderBusy else { return false }
        let (cachedSnap, cachedRev) = appearancePreferences.cachedSharedSnapshotWithRevision()
        let blockedDeferredPrefRev = max(
            suppressedDeferredPreferenceRevision ?? 0,
            dismissedDeferredPreferenceRevision ?? 0
        )
        guard lastSubmittedRenderingDocGen == documentGeneration,
              cachedRev > max(lastSubmittedRenderingPreferenceRevision, blockedDeferredPrefRev) else { return false }
        // QS-11: When Follow is paused or has waiting lines, apply native toolbar/notice label
        // updates without triggering a disruptive re-render that could lose selection or commit waiting lines.
        if followState.enabled && (followState.paused || followState.linesWaiting) {
            reconcileNativePreferenceLabelsIfNeeded(from: cachedSnap, revision: cachedRev)
            return false
        }
        reconcileRefreshedPreferences(cachedSnap, revision: cachedRev, forDocGen: documentGeneration)
        return isRenderBusy
    }

    private func flushPendingPreferenceReRenderIfNeeded(forDocGen capturedDocGen: Int) {
        guard self.pendingPreferenceReRenderNeeded,
              self.documentGeneration == capturedDocGen,
              self.isWebViewLoaded,
              self.pendingMarkdown != nil,
              !self.isRenderBusy else {
            return
        }
        // QS-05: Never flush a preference-driven content re-render while Follow is paused or
        // still has waiting lines — doing so would re-render the old baseline with non-Follow
        // defaults and clear `linesWaiting` prematurely. Keep the flag pending and apply native
        // labels/theme only until Follow resumes or stops.
        if self.followState.enabled && (self.followState.paused || self.followState.linesWaiting) {
            if let latest = self.latestRefreshedPreferencesForDoc, latest.docGen == capturedDocGen {
                self.reconcileNativePreferenceLabelsIfNeeded(from: latest.prefs, revision: latest.revision)
            }
            return
        }
        self.pendingPreferenceReRenderNeeded = false
        let effectiveHandledPrefRev = max(
            self.lastSubmittedRenderingPreferenceRevision,
            self.suppressedDeferredPreferenceRevision ?? 0,
            self.dismissedDeferredPreferenceRevision ?? 0
        )
        if let latest = self.latestRefreshedPreferencesForDoc,
           latest.docGen == capturedDocGen,
           self.lastSubmittedRenderingDocGen == capturedDocGen,
           latest.revision <= effectiveHandledPrefRev {
            return
        }
        self.renderCurrentMode(force: false)
    }

    private func renderCurrentMode(force: Bool = false, completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        if currentViewMode == .preview {
            renderPendingMarkdown(completion: completion)
        } else {
            let deferForSelection = !force && hasCommittedUsableRenderForCurrentDocument && webView?.isHidden == false
            renderSourceView(deferForSelection: deferForSelection, completion: completion)
        }
    }

    func renderCurrentModeForTesting(completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        renderCurrentMode(completion: completion)
    }
    
    private func renderSourceView(deferForSelection: Bool = false, completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        logDiagnosticStage(.sourceMode)
        let usageRenderVersion = renderVersion.next()
        usage.rendering()
        usageReady = false
        guard let content = pendingMarkdown else {
            clearRenderBusy()
            completion?(.failed)
            os_log("🟡 renderSourceView called but pendingMarkdown is nil", log: logger, type: .debug)
            return
        }
        
        guard isWebViewLoaded, let activeWebView = webView else {
            clearRenderBusy()
            if rendererBundleSchemeHandler == nil {
                completion?(.failed)
            } else if let completion {
                pendingHandshakeReloadCompletions.append(completion)
            }
            os_log("🟡 renderSourceView called but WebView not ready", log: logger, type: .debug)
            return
        }

        activeRenderBusyToken = usageRenderVersion
        needsInitialRenderForCurrentDocument = false
        if !deferForSelection {
            activeWebView.evaluateJavaScript("window.clearDiffMarks && window.clearDiffMarks();", completionHandler: nil)
        }
        os_log("🔵 renderSourceView called with content length: %d", log: logger, type: .debug, content.count)
        
        guard let contentData = try? JSONSerialization.data(withJSONObject: [content], options: []),
              let contentJsonArray = String(data: contentData, encoding: .utf8) else {
            clearRenderBusy(token: usageRenderVersion)
            stopFollowing()
            completion?(.failed)
            os_log("🔴 Failed to encode content to JSON", log: self.logger, type: .error)
            return
        }
        
        let safeContentArg = String(contentJsonArray.dropFirst().dropLast())
        
        let theme = currentThemeString()
        
        let capturedPrevForSource = self.prevMarkdown
        self.prevMarkdown = nil

        // Always stage replacement feedback & copy generation whenever a usable visible DOM exists,
        // even for forced Source reloads (`deferForSelection == false`), so a failed reload never
        // retires the still-visible Source view's active copy/report controls (Q22-22).
        let shouldStageFeedback = deferForSelection || (hasCommittedUsableRenderForCurrentDocument && activeWebView.isHidden == false)
        let feedbackGeneration: String
        if shouldStageFeedback {
            feedbackGeneration = errorRegistry.stageDocument()
        } else {
            // Preserve the document delivery epoch across same-file forced Source reloads so an
            // in-flight Report/Review failure still presents its fallback overlay (Q17-03).
            feedbackGeneration = errorRegistry.rotateScopeForSameDocument()
            stagedCommittedSnapshot = nil
            diagramExportBridge.retireNotices(forScopeChangedTo: feedbackGeneration)
        }
        let sourceURL = currentURL
        let capturedDocGen = documentGeneration
        let capturedLineOffset = windowStartLine
        let capturedWindowLineUnknown = windowStartLineUnknown
        let capturedWindowEnd = windowEndByte
        let capturedWindowObservedSize = windowObservedFileSize
        let capturedHasIncompleteTrailing = windowHasIncompleteTrailingSequence
        let capturedWindowMetadata = currentFeedbackWindowMetadata(
            url: sourceURL,
            windowOmitsLeadingContent: windowOmitsLeadingContent,
            windowEndByte: capturedWindowEnd,
            observedFileSize: capturedWindowObservedSize,
            isTruncated: previewIsTruncated,
            hasIncompleteTrailingSequence: capturedHasIncompleteTrailing,
            startLineUnknown: capturedWindowLineUnknown
        )
        let capturedCanOpenInHostApp = !isObservedBeyondAppLimit
        let capturedPreviewMode = self.currentPreviewMode
        let (prefSnapshot, capturedPrefRevision) = appearancePreferences.cachedSharedSnapshotWithRevision()
        reconcileNativePreferenceLabelsIfNeeded(from: prefSnapshot, revision: capturedPrefRevision)
        let capturedBaseFont = AppearancePreference.validatedBaseFontSize(prefSnapshot["baseFontSize"])
        let capturedFinderFont = AppearancePreference.validatedFinderPaneFontSize(prefSnapshot["finderPaneFontSize"])
        let capturedFontSize: Double = (capturedPreviewMode == .compact) ? capturedFinderFont : capturedBaseFont
        let capturedPreferences = WebRendererHost.RenderingPreferences(fromSnapshot: prefSnapshot, fontSizeOverride: capturedFontSize)
        self.lastSubmittedRenderingPreferences = capturedPreferences
        self.lastSubmittedRenderingDocGen = capturedDocGen
        self.lastSubmittedRenderingPreferenceRevision = capturedPrefRevision
        self.fontSizeUpdateToken &+= 1
        self.inFlightFontSizeUpdate = nil
        self.fontSizeFallbackRetriedRevision = nil
        let frozenMode = effectiveAppearanceMode.rawValue
        let frozenOverrides: [String: Any] = [
            "preferredAppearanceMode": frozenMode,
            "baseFontSize": capturedBaseFont,
            "finderPaneFontSize": capturedFinderFont,
            "showLineNumbers": capturedPreferences.showLineNumbers,
            "showCopyButtons": capturedPreferences.showCopyButtons,
            "uiLanguage": capturedPreferences.uiLanguage,
            "codeHighlightTheme": capturedPreferences.codeHighlightTheme,
        ]
        let sourceCanonicalPath = pendingRenderCanonicalPath ?? currentDocumentCanonicalPath ?? currentURL?.standardizedFileURL.path
        let sourceCanonicalBaseDirectory = pendingRenderCanonicalBaseDirectory ?? currentDocumentCanonicalBaseDirectory
        let capturedWindowOmitsLeadingContent = windowOmitsLeadingContent
        stagedCommittedSnapshot = StagedCommittedSnapshot(
            generation: feedbackGeneration,
            renderVersion: usageRenderVersion,
            isSameScopeAppend: false,
            content: content,
            windowStartByte: windowStartByte,
            windowOmitsLeadingContent: capturedWindowOmitsLeadingContent,
            windowEndByte: capturedWindowEnd,
            windowStartLine: capturedLineOffset,
            windowStartLineUnknown: capturedWindowLineUnknown,
            fileSize: capturedWindowObservedSize,
            readLimit: previewReadLimit,
            isTruncated: previewIsTruncated,
            hasIncompleteTrailingSequence: capturedHasIncompleteTrailing,
            showCopyButtons: capturedPreferences.showCopyButtons,
            renderingPreferences: capturedPreferences,
            renderingPreferenceRevision: capturedPrefRevision,
            imageResourceGeneration: nil,
            retiresImageResources: true,
            isAutomaticFollowTail: false,
            followSession: nil,
            unreadableImageCause: nil,
            revision: previewRevision,
            tailSnapshot: lastTailSnapshot,
            canonicalPath: sourceCanonicalPath,
            canonicalBaseDirectory: sourceCanonicalBaseDirectory
        )
        if shouldStageFeedback {
            errorRegistry.setStagedContext(
                forGeneration: feedbackGeneration,
                sourceContext: { (content, sourceURL) },
                sourceLineOffset: { capturedLineOffset },
                sourceVirtualWrapperLines: nil,
                sourceWindowMetadata: { capturedWindowMetadata },
                captureSettingsOverrides: { frozenOverrides }
            )
            activeWebView.evaluateJavaScript("window.setFeedbackGeneration && window.setFeedbackGeneration('\(feedbackGeneration)', { sameDocument: true });", completionHandler: nil)
        } else {
            errorRegistry.sourceContext = { (content, sourceURL) }
            errorRegistry.sourceLineOffset = { capturedLineOffset }
            errorRegistry.sourceVirtualWrapperLines = nil
            errorRegistry.sourceWindowMetadata = { capturedWindowMetadata }
            errorRegistry.captureSettingsOverrides = { frozenOverrides }
            activeCopyGeneration = feedbackGeneration
            activeWebView.evaluateJavaScript("window.setFeedbackGeneration && window.setFeedbackGeneration('\(feedbackGeneration)', { sameDocument: false });", completionHandler: nil)
        }
        var sourceOptionsObject: [String: Any] = [
            "format": currentURL?.pathExtension.lowercased() == "tsv" ? "tsv" : "markdown",
            "isTruncated": previewIsTruncated,
            "context": capturedPreviewMode == .compact ? "finder" : "quicklook",
            "documentGeneration": feedbackGeneration,
            "renderVersion": usageRenderVersion,
            "canOpenInHostApp": capturedCanOpenInHostApp,
            "deferForSelection": deferForSelection,
            "selectionCopy": SelectionCopyBridge.enabled(expanded: capturedPreviewMode != .compact, visible: true, fileExtension: currentURL?.pathExtension),
        ]
        // Pass active tail window line offset, bounded-unknown line flag, and byte-offset flag ONLY
        // when actual document content (beyond any leading BOM) was omitted so Source view never
        // labels a followed tail as line 1 or treats middle-of-file `---` as YAML front matter
        // while preserving front matter on BOM-only cuts (Q7-10, Q8-04, Q9-09, R44 F-10).
        if capturedWindowOmitsLeadingContent {
            if capturedWindowLineUnknown {
                sourceOptionsObject["sourceLineStartUnknown"] = true
            } else if capturedLineOffset > 0 {
                sourceOptionsObject["sourceLineStart"] = capturedLineOffset
            }
            sourceOptionsObject["windowStartsAfterByteZero"] = true
        }
        // Apply full rendering preference snapshot (fontSize, showLineNumbers, uiLanguage, contentsSide,
        // showCopyButtons, defaultCopyFormat) so Source mode matches Preview on reuse and rebuild (S2-21).
        WebRendererHost.applyRenderingPreferences(to: &sourceOptionsObject, preferences: capturedPreferences)
        // Use the off-main resolved canonical path (never calling resolvingSymlinksInPath on main, Q12-12).
        let canonicalPath = sourceCanonicalPath
        sourceOptionsObject["documentId"] = canonicalPath.map { ReadingJourneyStore.documentID(canonicalPath: $0) } ?? "quicklook-doc-\(capturedDocGen)"
        if let canonicalPath, !showsTailWindow && !followState.enabled {
            sourceOptionsObject.merge(ReadingJourneyBridge.options(canonicalPath: canonicalPath)) { _, new in new }
        }
        let capturedZoomRevForSnapshot = activeWebView.userZoomRevision
        let submittedSnapshotZoom: Double? = (sourceOptionsObject["readingState"] as? [String: Any])?["zoom"] as? Double
        if sourceOptionsObject["readingState"] != nil {
            appliedReadingSnapshotDocGen = capturedDocGen
            legacyScrollFallbackResolvedDocGen = capturedDocGen
            pendingDeferredReadingRestoreDocGen = -1
            cancelPendingLegacyScrollFallback()
        } else {
            renderStartUserZoomRevisionForReading = capturedZoomRevForSnapshot
            // Pass validated Quick Look global/current zoom directly in render options so
            // `beginReadingRender` cancelling an unexecuted RAF never drops zoom back to 100% (Q15-06).
            let desiredZoomCG = pendingZoomToApplyAfterHandshake
                ?? webView?.readingZoom
                ?? NativeMagnifyingWebView.initialReadingZoom(from: appearancePreferences)
            let desiredZoom = Double(desiredZoomCG)
            if desiredZoom.isFinite && desiredZoom > 0 {
                sourceOptionsObject["initialZoom"] = desiredZoom
            }
        }
        guard let optionsData=try? JSONSerialization.data(withJSONObject:sourceOptionsObject),let sourceOptions=String(data:optionsData,encoding:.utf8) else {
            clearRenderBusy(token: usageRenderVersion)
            if shouldStageFeedback {
                discardStagedCandidate(generation: feedbackGeneration)
            }
            completion?(.failed)
            return
        }

        let prevArg: String
        if let prev = capturedPrevForSource, !prev.isEmpty,
           let prevData = try? JSONSerialization.data(withJSONObject: [prev]),
           let prevJson = String(data: prevData, encoding: .utf8) {
            prevArg = String(prevJson.dropFirst().dropLast())
        } else {
            prevArg = "undefined"
        }

        // Require positive terminal status from window.lastRenderStatus() bound to THIS generation
        // and render version — failing closed if either identity field is absent (Q22-16, R46 F-02, R52 W-01).
        let callJs = """
        (function() {
            try {
                window.renderSource(\(safeContentArg), "\(theme)", \(prevArg), \(sourceOptions));
                var statusObj = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
                var status = statusObj && typeof statusObj.status === 'string' ? statusObj.status : 'unverified';
                var statusGen = statusObj && typeof statusObj.documentGeneration === 'string' ? statusObj.documentGeneration : null;
                var statusVer = statusObj && typeof statusObj.renderVersion === 'number' ? statusObj.renderVersion : null;
                var readingZoom = statusObj && typeof statusObj.readingZoom === 'number' ? statusObj.readingZoom : (typeof window.getReadingZoom === 'function' ? window.getReadingZoom() : null);
                var genMatches = (statusGen === '\(feedbackGeneration)') && (statusVer === \(usageRenderVersion));
                return { ok: status === 'completed' && genMatches, status: genMatches ? status : 'superseded', documentGeneration: statusGen, renderVersion: statusVer, readingZoom: readingZoom };
            } catch(e) {
                return { ok: false, status: 'failed' };
            }
        })();
        """
        let asyncCallJs = """
        try {
            await Promise.resolve(window.renderSource(\(safeContentArg), "\(theme)", \(prevArg), \(sourceOptions)));
            const statusObj = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null;
            const status = statusObj && typeof statusObj.status === 'string' ? statusObj.status : 'unverified';
            const statusGen = statusObj && typeof statusObj.documentGeneration === 'string' ? statusObj.documentGeneration : null;
            const statusVer = statusObj && typeof statusObj.renderVersion === 'number' ? statusObj.renderVersion : null;
            const readingZoom = statusObj && typeof statusObj.readingZoom === 'number' ? statusObj.readingZoom : (typeof window.getReadingZoom === 'function' ? window.getReadingZoom() : null);
            const genMatches = (statusGen === '\(feedbackGeneration)') && (statusVer === \(usageRenderVersion));
            return { ok: status === 'completed' && genMatches, status: genMatches ? status : 'superseded', documentGeneration: statusGen, renderVersion: statusVer, readingZoom: readingZoom };
        } catch(e) {
            return { ok: false, status: 'failed' };
        }
        """
        
        let sourceOwner = RenderSubmissionOwner(
            renderVersion: usageRenderVersion,
            documentGeneration: capturedDocGen,
            url: sourceURL,
            stagedFeedbackGeneration: feedbackGeneration,
            submittedContent: content,
            submittedWindowStartByte: windowStartByte,
            completion: completion
        )
        cancelRenderTimeout()
        activeRenderOwner = sourceOwner
        let sourceDeadlineSeconds = renderTimeoutIntervalForTesting ?? renderTimeoutInterval
        let probeTimeoutSeconds = selectionProbeTimeoutForTesting ?? min(3.0, max(0.05, sourceDeadlineSeconds))
        scheduleRenderDeadline(
            owner: sourceOwner,
            currentWebView: activeWebView,
            capturedDocGen: capturedDocGen,
            capturedRenderVersion: usageRenderVersion,
            capturedURL: sourceURL,
            feedbackGeneration: feedbackGeneration,
            renderDeadlineSeconds: sourceDeadlineSeconds,
            probeTimeoutSeconds: probeTimeoutSeconds,
            failureKind: .source,
            settingsOverrides: frozenOverrides,
            discardStagedOnTimeout: shouldStageFeedback,
            allowSelectionDeferral: deferForSelection
        )

        let handleSourceResult: (Any?, Error?) -> Void = { [weak self, weak activeWebView] (innerResult, innerError) in
            guard let self else {
                sourceOwner.settle(.cancelled)
                return
            }
            // Check per-render ownership BEFORE disarming the active deadline so a superseded source render
            // can never cancel a newer render's timeout (Q7-01, Q7-03).
            guard self.activeRenderOwner === sourceOwner, !sourceOwner.isSettled else {
                sourceOwner.settle(.cancelled)
                return
            }
            // R46 F-02: Mirror the Markdown cancellation guard — once `cancelPendingRender` is in
            // flight for this Source submission, ignore a racing render-promise callback whose
            // global `lastRenderStatus()` reflects restored revision A and let `handleCancelReply`
            // remain the sole arbiter of commit vs. cancellation.
            if sourceOwner.awaitingCancellationReply {
                return
            }
            self.activeRenderOwner = nil
            self.clearRenderBusy(token: usageRenderVersion)
            guard let activeWebView, self.webView === activeWebView,
                  self.documentGeneration == capturedDocGen,
                  self.renderVersion.isCurrent(usageRenderVersion) else {
                sourceOwner.settle(.cancelled)
                return
            }
            if let innerError = innerError {
                self.scrollToTopAfterRender = false
                let nsError = innerError as NSError
                os_log("🔴 JS Execution Error (renderSource domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                self.usageReady = false
                self.isSearchReady = false
                self.showFailure(.source, error: innerError, forGeneration: feedbackGeneration, settingsOverrides: frozenOverrides)
                if shouldStageFeedback {
                    self.discardStagedCandidate(generation: feedbackGeneration)
                }
                sourceOwner.settle(.failed)
            } else {
                let statusDict = innerResult as? [String: Any]
                let status = (statusDict?["status"] as? String)
                    ?? ((statusDict?["status"] as? [String: Any])?["status"] as? String)
                let statusGen = (statusDict?["documentGeneration"] as? String)
                    ?? ((statusDict?["status"] as? [String: Any])?["documentGeneration"] as? String)
                let statusVer = (statusDict?["renderVersion"] as? Int)
                    ?? ((statusDict?["status"] as? [String: Any])?["renderVersion"] as? Int)
                let explicitOk = statusDict?["ok"] as? Bool
                let generationMismatch = (statusGen != nil && !statusGen!.isEmpty && statusGen != feedbackGeneration)
                    || (statusVer != nil && statusVer != usageRenderVersion)
                if status == "superseded" || generationMismatch {
                    if shouldStageFeedback {
                        self.discardStagedCandidate(generation: feedbackGeneration)
                    }
                    sourceOwner.settle(.cancelled)
                    self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                    return
                }
                // Process explicit failure/invalidation/ok==false BEFORE any positive signal so an
                // error page that already published `domCommitted` can never be treated as succeeded (Q24-04).
                if status == "failed" || status == "invalidated" || explicitOk == false {
                    self.usageReady = false
                    self.isSearchReady = false
                    os_log("🔴 renderSource reported explicit failure status", log: self.logger, type: .error)
                    self.showFailure(.source, forGeneration: feedbackGeneration, settingsOverrides: frozenOverrides)
                    if shouldStageFeedback {
                        self.discardStagedCandidate(generation: feedbackGeneration)
                    }
                    sourceOwner.settle(.failed)
                    self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                    return
                }
                // Require an explicit positive terminal `completed` status; `domCommitted` assigns
                // ownership only and cannot override an unverified or failed Source render (Q22-16, Q24-04).
                let verifiedByStatus = (status == "completed") && (explicitOk != false)
                if verifiedByStatus {
                    // Commit the source owner's window offset and usable-render marker so failed polls
                    // never rebuild an already-visible Source view (Q9-08, Q12-07).
                    self.lastCommittedWindowStartByte = sourceOwner.submittedWindowStartByte
                    self.lastCommittedWindowOmitsLeadingContent = capturedWindowOmitsLeadingContent
                    self.committedShowCopyButtons = capturedPreferences.showCopyButtons
                    self.lastCommittedRenderingPreferences = capturedPreferences
                    self.lastCommittedRenderingDocGen = capturedDocGen
                    self.lastCommittedRenderingPreferenceRevision = max(
                        self.lastCommittedRenderingPreferenceRevision,
                        capturedPrefRevision
                    )
                    if let supPrefRev = self.suppressedDeferredPreferenceRevision,
                       capturedPrefRevision >= supPrefRev {
                        self.suppressedDeferredPreferenceRevision = nil
                        self.dismissedDeferredPreferenceRevision = nil
                    }
                    self.hasCommittedUsableRenderForCurrentDocument = true
                    self.commitDOMGeneration(feedbackGeneration)
                    // R62 Q-F04: Adopt the renderer's effective zoom (including snapshot zoom
                    // passed inline in render options) so the first pinch starts from it.
                    let effectiveSourceZoom = (statusDict?["readingZoom"] as? NSNumber)?.doubleValue
                        ?? ((statusDict?["status"] as? [String: Any])?["readingZoom"] as? NSNumber)?.doubleValue
                        ?? submittedSnapshotZoom
                    if let effectiveSourceZoom, effectiveSourceZoom.isFinite, effectiveSourceZoom > 0 {
                        activeWebView.adoptRenderSnapshotZoom(
                            CGFloat(effectiveSourceZoom),
                            capturedUserZoomRevision: capturedZoomRevForSnapshot
                        )
                    }
                    // R61 Q-F03 & R62 Q-F07: Apply deferred semantic snapshot OR legacy scroll
                    // fallback on initial Source View commit just like Preview completion.
                    if self.pendingDeferredReadingRestoreDocGen == capturedDocGen
                        || self.appliedReadingSnapshotDocGen != capturedDocGen {
                        self.applyDeferredReadingSnapshotIfEligible()
                    }
                    self.resolveInitialReadingPositionAfterCommit(
                        forDocGen: capturedDocGen,
                        renderVersion: usageRenderVersion,
                        url: sourceURL,
                        canonicalPath: canonicalPath,
                        webView: activeWebView,
                        feedbackGeneration: feedbackGeneration
                    )
                    activeWebView.isHidden = false
                    self.removeResolvedRenderNotices()
                    self.refreshLimitRecovery()
                    self.usageReady = true
                    self.usage.rendered()
                    self.isSearchReady = true
                    os_log("🔵 JS Execution Result (renderSource): completed", log: self.logger, type: .debug)
                    sourceOwner.settle(.succeeded)
                    self.completePendingSearchRequest()
                    self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                } else {
                    self.usageReady = false
                    self.isSearchReady = false
                    os_log("🔴 renderSource reported unverified or failed render status", log: self.logger, type: .error)
                    self.showFailure(.source, forGeneration: feedbackGeneration, settingsOverrides: frozenOverrides)
                    if shouldStageFeedback {
                        self.discardStagedCandidate(generation: feedbackGeneration)
                    }
                    sourceOwner.settle(.failed)
                    self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                }
            }
        }
        if deferForSelection, let asyncRunner = asyncScriptRunnerForTesting {
            asyncRunner(asyncCallJs) { result in
                switch result {
                case .success(let value): handleSourceResult(value, nil)
                case .failure(let error): handleSourceResult(nil, error)
                }
            }
        } else if let runner = evalScriptRunnerForTesting {
            runner(callJs, handleSourceResult)
        } else if deferForSelection {
            activeWebView.callAsyncJavaScript(asyncCallJs, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let value): handleSourceResult(value, nil)
                case .failure(let error): handleSourceResult(nil, error)
                }
            }
        } else {
            activeWebView.evaluateJavaScript(callJs, completionHandler: handleSourceResult)
        }
    }
    
    @objc private func zoomIn() {
        guard let webView else { return }
        webView.stepReadingZoom(0.1)
        os_log("🔵 readingZoom in: %.2f", log: logger, type: .debug, webView.readingZoom)
    }
    
    @objc private func zoomOut() {
        guard let webView else { return }
        webView.stepReadingZoom(-0.1)
        os_log("🔵 readingZoom out: %.2f", log: logger, type: .debug, webView.readingZoom)
    }
    
    @objc private func resetZoom() {
        guard isWebViewLoaded, let activeWebView = webView else { return }
        let capturedDocGen = documentGeneration
        activeWebView.stepReadingZoom { [weak self, weak activeWebView] succeeded in
            guard let self, let activeWebView,
                  self.webView === activeWebView,
                  self.documentGeneration == capturedDocGen,
                  succeeded else { return }
            self.showToolbarFeedbackToast(NSLocalizedString("Zoom reset", comment: "Reset zoom toast"))
            os_log("🔵 readingZoom reset", log: self.logger, type: .debug)
        }
    }

    @objc private func reloadFileManually() {
        os_log("🔄 Manual reload triggered by button/shortcut", log: logger, type: .default)
        let capturedDocGen = documentGeneration
        reloadFromDisk(force: true) { [weak self] outcome in
            guard let self, self.documentGeneration == capturedDocGen else { return }
            switch outcome {
            case .succeeded:
                self.showToolbarFeedbackToast(NSLocalizedString("Document reloaded", comment: "Reload success toast"), iconName: "checkmark.circle.fill")
            case .failed:
                self.showToolbarFeedbackToast(NSLocalizedString("Reload failed", comment: "Reload failure toast"), iconName: "exclamationmark.triangle.fill")
            case .cancelled:
                break
            }
        }
    }
    
    /// The process can host multiple remote views; do not steal another window's keys.
    func handleMonitoredKeyDownEvent(_ event: NSEvent) -> NSEvent? {
        guard let window = view.window, event.windowNumber == window.windowNumber else { return event }
        return handleKeyDownEvent(event)
    }

    /// The renderer converts and reports the copy; the selectionCopy bridge writes the clipboard.
    private func copySelectionAsMarkdown() {
        guard selectionCopyEnabled else { return }
        webView?.evaluateJavaScript("window.copyQuickLookSelection && window.copyQuickLookSelection('markdown');", completionHandler: nil)
    }

    private func currentSearchWindowPlacement() -> SearchWindowPlacement? {
        if let window = view.window, let screen = window.screen,
           let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return SearchWindowPlacement(frame: window.frame, displayID: id.uint32Value)
        }
        return nil
    }

    private func retireActiveSearchLaunchState() {
        searchLaunchToken &+= 1
        activeSearchLaunchToken = nil
        activeSearchSizeRecheckToken = nil
        activeSearchLaunchKey = nil
        activeSearchRequestDeadlineUptime = nil
        activeSearchSizeRecheckAttempts = 0
    }

    private func requestSearch() {
        os_log("QuickLook find requested (renderer=%d, search=%d)", log: logger, type: .default,
               isWebViewLoaded, isSearchReady)
        // Coalesce repeated equivalent Find requests while a metadata recheck is already in flight
        // (EVEN when the last observation was over the 32 MiB limit, because the paused-Follow probe
        // exists specifically to recheck whether the file shrank) OR while an in-range host launch
        // is already in flight (never letting a launch suppress a newer local >32 MiB refusal) (Q16-14, Q22-34, Q26-04).
        let requiresLiveRecheck = requiresLiveSizeRecheckForHandoff
        if let url = currentURL,
           (activeSearchSizeRecheckToken != nil || (activeSearchLaunchToken != nil && !isObservedBeyondAppLimit)),
           let key = activeSearchLaunchKey,
           key == SearchLaunchCoalesceKey(
               docGen: documentGeneration,
               url: url,
               placement: currentSearchWindowPlacement(),
               revision: previewRevision,
               fileSize: previewFileSize,
               pausedFollow: requiresLiveRecheck
           ) {
            return
        }
        // Allocate a fresh intent token before any early local rejection so an older in-flight
        // search launch completion can never dismiss this attempt's notice or toast (Q16-14).
        retireActiveSearchLaunchState()
        pendingSearchRequest = true
        pendingSearchRequestBoundToDocument = (currentURL != nil)
        completePendingSearchRequest()
    }

    /// Dispatches or attaches to a bounded physical metadata lookup for Search so bursts and
    /// post-timeout retries for the same `(docGen, path, revision)` reuse an already-blocked call
    /// while capping total physical workers even across revision changes (Q26-04).
    private func dispatchBoundedSearchSizeProbe(
        url: URL,
        capturedDocGen: Int,
        revision: PreviewFileRevision?,
        startReadEpoch: UInt64,
        startSizeEpoch: UInt64,
        recheckToken: UInt64,
        knownOriginallySymlink: Bool?,
        metadataLookup: ((URL) -> (isSymlink: Bool, canonicalPath: String))?,
        timeoutSeconds: TimeInterval,
        sizeProbe: ((URL) throws -> UInt64)?,
        finish: @escaping (Result<UInt64, Error>) -> Void
    ) {
        let pathKey = currentDocumentCanonicalPath ?? url.standardizedFileURL.path
        // QS-07: Reuse an active physical search size probe ONLY when both read and size epochs
        // match, so a second Find never joins a stale probe started before a newer observation.
        if let existing = activePhysicalSearchSizeProbes.first(where: {
            $0.docGen == capturedDocGen
                && $0.pathKey == pathKey
                && $0.revision == revision
                && $0.startReadEpoch == startReadEpoch
                && $0.startSizeEpoch == startSizeEpoch
        }) {
            existing.attachWaiter(token: recheckToken, timeout: timeoutSeconds, handler: finish)
            return
        }
        let maxProbes = max(1, maxPhysicalSearchSizeProbesForTesting ?? defaultMaxPhysicalSearchSizeProbes)
        guard tryAcquireSearchSizeProbeSlot(maxProbes: maxProbes) else {
            finish(.failure(NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY))))
            return
        }

        let probe = ActivePhysicalSearchSizeProbe(
            docGen: capturedDocGen,
            pathKey: pathKey,
            revision: revision,
            startReadEpoch: startReadEpoch,
            startSizeEpoch: startSizeEpoch
        )
        probe.onAllWaitersRetired = { [weak self, weak probe] in
            guard let self, let probe else { return }
            self.retireSearchSizeProbeToStalled(probe)
        }
        probe.attachWaiter(token: recheckToken, timeout: timeoutSeconds, handler: finish)
        activePhysicalSearchSizeProbes.append(probe)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result<UInt64, Error> {
                if let sizeProbe {
                    return try sizeProbe(url)
                }
                let rejectSymlink = self?.resolveRejectSymlinkOffMain(
                    knownOriginallySymlink: knownOriginallySymlink,
                    url: url,
                    capturedDocGen: capturedDocGen,
                    metadataLookup: metadataLookup
                ) ?? !(knownOriginallySymlink ?? false)
                return try PreviewFileReader.revision(at: url, rejectSymlink: rejectSymlink).size
            }
            if let self {
                self.finishSearchSizeProbeSlot(probe)
            }
            DispatchQueue.main.async {
                if let self {
                    self.activePhysicalSearchSizeProbes.removeAll { $0 === probe }
                }
                probe.deliver(result)
            }
        }
    }

    func completePendingSearchRequest(allowWhilePreparing: Bool = false) {
        // Hold early Command-F until initial preparation supplies the file size in `applyWindow`
        // so oversized (>32 MiB) files stay in Quick Look instead of launching the host app (Q11-03).
        guard allowWhilePreparing || !initialPreparationInFlight else { return }
        let placement = currentSearchWindowPlacement()
        guard pendingSearchRequest, let currentURL,
              let url = DocumentOpenRequest.searchURL(for: currentURL, placement: placement) else { return }

        let requiresLiveSizeRecheck = requiresLiveSizeRecheckForHandoff
        let coalesceKey = SearchLaunchCoalesceKey(
            docGen: documentGeneration,
            url: currentURL,
            placement: placement,
            revision: previewRevision,
            fileSize: previewFileSize,
            pausedFollow: requiresLiveSizeRecheck
        )

        let fullSearchBudget = max(0.05, fileReadTimeoutIntervalForTesting ?? fileReadTimeoutInterval)
        let ensureSearchRequestDeadline: () -> TimeInterval = {
            if let existing = self.activeSearchRequestDeadlineUptime {
                return existing
            }
            let deadline = ProcessInfo.processInfo.systemUptime + fullSearchBudget
            self.activeSearchRequestDeadlineUptime = deadline
            return deadline
        }
        let maxEpochRechecks = max(0, maxSearchSizeRecheckAttemptsForTesting ?? defaultMaxSearchSizeRecheckAttempts)
        let shouldRetrySearchAfterEpochChange: () -> Bool = {
            // QS-05: Always accept genuinely newer `.stable` size immediately without counting
            // against failing retries; otherwise honor ONE original Find deadline and retry cap.
            if case .stable = self.previewFileSizeState {
                return true
            }
            let now = ProcessInfo.processInfo.systemUptime
            let remaining = (self.activeSearchRequestDeadlineUptime ?? 0) - now
            guard remaining > 0.05, self.activeSearchSizeRecheckAttempts < maxEpochRechecks else {
                return false
            }
            self.activeSearchSizeRecheckAttempts += 1
            return true
        }
        let clearSearchRequestBudget: () -> Void = {
            self.activeSearchRequestDeadlineUptime = nil
            self.activeSearchSizeRecheckAttempts = 0
        }
        let settleSupersededSearchAfterBudgetExhausted: () -> Void = {
            // QS-04: Never fall through to a superseded size result when an epoch mismatch exhausts
            // the retry cap or deadline; preserve the newer size observation and show oversized or
            // retryable size-check guidance instead of launching host Search on stale bytes.
            self.activeSearchLaunchKey = nil
            clearSearchRequestBudget()
            if self.isObservedBeyondAppLimit {
                self.showFailure(.search)
                self.showToast(
                    message: NSLocalizedString("Search in FluxMarkdown", comment: "Search guidance title"),
                    hint: ErrorFeedback.text(PreviewLimitNotice.revealGuidance),
                    iconName: "info.circle.fill",
                    duration: 6,
                    isSearchToast: true
                )
            } else {
                self.showSearchSizeCheckFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
            }
        }

        // When Follow is paused/waiting OR suspended after status-probe failure, ALWAYS run a
        // bounded metadata-only size recheck before launching or rejecting Search — even if
        // `previewFileSizeState` was `.stable` — so growth past 32 MiB or shrinkage back under
        // 32 MiB is reflected without disturbing the displayed preview (Q14-02, Q26-04, R42 F-10).
        if requiresLiveSizeRecheck {
            pendingSearchRequest = false
            pendingSearchRequestBoundToDocument = false
            let deadline = ensureSearchRequestDeadline()
            let remainingBudget = deadline - ProcessInfo.processInfo.systemUptime
            guard remainingBudget > 0.01 else {
                activeSearchLaunchKey = nil
                clearSearchRequestBudget()
                showSearchSizeCheckFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
                return
            }
            let capturedDocGen = documentGeneration
            let capturedURL = currentURL
            let capturedReadEpoch = previewReadEpoch
            let capturedSizeEpoch = previewSizeObservationEpoch
            let capturedRevision = previewRevision
            let knownOriginallySymlink = currentURLOriginallySymlink
            let metadataLookup = metadataLookupForTesting
            searchLaunchToken &+= 1
            let recheckToken = searchLaunchToken
            activeSearchSizeRecheckToken = recheckToken
            activeSearchLaunchKey = coalesceKey
            let sizeProbe = searchSizeRecheckForTesting ?? readingLimitRecheckForTesting
            let timeoutSeconds = remainingBudget
            var settled = false
            let finishPausedRecheck: (Result<UInt64, Error>) -> Void = { [weak self] res in
                guard !settled else { return }
                settled = true
                guard let self,
                      self.documentGeneration == capturedDocGen,
                      self.currentURL == capturedURL,
                      self.searchLaunchToken == recheckToken else { return }
                if self.activeSearchSizeRecheckToken == recheckToken {
                    self.activeSearchSizeRecheckToken = nil
                }
                // If a newer snapshot or size observation arrived while this paused-Follow size probe
                // was in flight, re-evaluate Search within the original Find budget (Q23-08, Q26-05, QS-05).
                if self.previewReadEpoch != capturedReadEpoch || self.previewSizeObservationEpoch != capturedSizeEpoch {
                    if shouldRetrySearchAfterEpochChange() {
                        self.activeSearchLaunchKey = nil
                        self.pendingSearchRequest = true
                        self.pendingSearchRequestBoundToDocument = true
                        self.completePendingSearchRequest()
                    } else {
                        settleSupersededSearchAfterBudgetExhausted()
                    }
                    return
                }
                clearSearchRequestBudget()
                switch res {
                case .success(let freshSize):
                    self.previewFileSize = freshSize
                    self.previewSizeObservationEpoch &+= 1
                    if freshSize > UInt64(BoundedFileReader.documentLimit) {
                        self.activeSearchLaunchKey = nil
                        self.previewFileSizeState = .unstable(lastObserved: freshSize)
                        self.showFailure(.search)
                        self.showToast(
                            message: NSLocalizedString("Search in FluxMarkdown", comment: "Search guidance title"),
                            hint: ErrorFeedback.text(PreviewLimitNotice.revealGuidance),
                            iconName: "info.circle.fill",
                            duration: 6,
                            isSearchToast: true
                        )
                    } else {
                        self.previewFileSizeState = .stable(freshSize)
                        self.launchSearchInHost(
                            url: url,
                            placement: placement,
                            capturedDocGen: capturedDocGen,
                            capturedURL: capturedURL,
                            token: recheckToken
                        )
                    }
                case .failure(let error):
                    // Q33-05: Report paused-Follow size-check failure/timeout via
                    // `showSearchSizeCheckFailure(error)` while preserving latest known size state,
                    // reserving launch outcomes strictly for actually dispatched host requests.
                    self.activeSearchLaunchKey = nil
                    self.showSearchSizeCheckFailure(error)
                }
            }
            dispatchBoundedSearchSizeProbe(
                url: capturedURL,
                capturedDocGen: capturedDocGen,
                revision: capturedRevision,
                startReadEpoch: capturedReadEpoch,
                startSizeEpoch: capturedSizeEpoch,
                recheckToken: recheckToken,
                knownOriginallySymlink: knownOriginallySymlink,
                metadataLookup: metadataLookup,
                timeoutSeconds: timeoutSeconds,
                sizeProbe: sizeProbe,
                finish: finishPausedRecheck
            )
            return
        }

        // Distinguish a file-size check currently in progress (`changedDuringRead`) from a stable
        // size or failed read.
        switch previewFileSizeState {
        case .unstable(let lastObserved):
            // Q34-02 & F-11: When content reads are suppressed for a known failing revision
            // (even after the reload notice was dismissed), settle Find with ONE bounded
            // metadata-only size probe instead of waiting indefinitely on no-snapshot polls.
            if failedContentRevision != nil {
                pendingSearchRequest = false
                pendingSearchRequestBoundToDocument = false
                let deadline = ensureSearchRequestDeadline()
                let remainingBudget = deadline - ProcessInfo.processInfo.systemUptime
                guard remainingBudget > 0.01 else {
                    activeSearchLaunchKey = nil
                    clearSearchRequestBudget()
                    showSearchSizeCheckFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
                    return
                }
                let capturedDocGen = documentGeneration
                let capturedURL = currentURL
                let capturedReadEpoch = previewReadEpoch
                let capturedSizeEpoch = previewSizeObservationEpoch
                let capturedRevision = previewRevision
                let knownOriginallySymlink = currentURLOriginallySymlink
                let metadataLookup = metadataLookupForTesting
                searchLaunchToken &+= 1
                let recheckToken = searchLaunchToken
                activeSearchSizeRecheckToken = recheckToken
                activeSearchLaunchKey = coalesceKey
                let sizeProbe = searchSizeRecheckForTesting ?? readingLimitRecheckForTesting
                let timeoutSeconds = remainingBudget
                var settled = false
                let finishSuppressedSizeCheck: (Result<UInt64, Error>) -> Void = { [weak self] res in
                    guard !settled else { return }
                    settled = true
                    guard let self,
                          self.documentGeneration == capturedDocGen,
                          self.currentURL == capturedURL,
                          self.searchLaunchToken == recheckToken else { return }
                    if self.activeSearchSizeRecheckToken == recheckToken {
                        self.activeSearchSizeRecheckToken = nil
                    }
                    if self.previewReadEpoch != capturedReadEpoch || self.previewSizeObservationEpoch != capturedSizeEpoch {
                        if shouldRetrySearchAfterEpochChange() {
                            self.activeSearchLaunchKey = nil
                            self.pendingSearchRequest = true
                            self.pendingSearchRequestBoundToDocument = true
                            self.completePendingSearchRequest()
                        } else {
                            settleSupersededSearchAfterBudgetExhausted()
                        }
                        return
                    }
                    clearSearchRequestBudget()
                    switch res {
                    case .success(let freshSize):
                        self.previewFileSize = freshSize
                        self.previewSizeObservationEpoch &+= 1
                        if freshSize > UInt64(BoundedFileReader.documentLimit) {
                            self.activeSearchLaunchKey = nil
                            self.previewFileSizeState = .unstable(lastObserved: freshSize)
                            self.showFailure(.search)
                            self.showToast(
                                message: NSLocalizedString("Search in FluxMarkdown", comment: "Search guidance title"),
                                hint: ErrorFeedback.text(PreviewLimitNotice.revealGuidance),
                                iconName: "info.circle.fill",
                                duration: 6,
                                isSearchToast: true
                            )
                        } else {
                            self.previewFileSizeState = .stable(freshSize)
                            self.launchSearchInHost(
                                url: url,
                                placement: placement,
                                capturedDocGen: capturedDocGen,
                                capturedURL: capturedURL,
                                token: recheckToken
                            )
                        }
                    case .failure(let error):
                        self.activeSearchLaunchKey = nil
                        self.showSearchSizeCheckFailure(error)
                    }
                }
                dispatchBoundedSearchSizeProbe(
                    url: capturedURL,
                    capturedDocGen: capturedDocGen,
                    revision: capturedRevision,
                    startReadEpoch: capturedReadEpoch,
                    startSizeEpoch: capturedSizeEpoch,
                    recheckToken: recheckToken,
                    knownOriginallySymlink: knownOriginallySymlink,
                    metadataLookup: metadataLookup,
                    timeoutSeconds: timeoutSeconds,
                    sizeProbe: sizeProbe,
                    finish: finishSuppressedSizeCheck
                )
                return
            }
            if unstableSearchRecheckAttempts < maxUnstableSearchRechecks {
                // Q34-02: Only consume a retry attempt when we actually start a reload; if a read
                // is already in flight, let its completion (including a no-snapshot result) settle Find.
                if !isFileReadInFlight && pendingUnstableResampleWorkItem == nil {
                    unstableSearchRecheckAttempts += 1
                    reloadFromDisk(force: false, onlyIfChanged: false)
                }
                return
            }
            pendingSearchRequest = false
            pendingSearchRequestBoundToDocument = false
            clearSearchRequestBudget()
            showFailure(.search)
            let hint = lastObserved > UInt64(BoundedFileReader.documentLimit)
                ? ErrorFeedback.text(PreviewLimitNotice.revealGuidance)
                : NSLocalizedString("Double-click the file, then press ⌘F to search.", comment: "Search guidance after host refuses app launch")
            showToast(
                message: NSLocalizedString("Search in FluxMarkdown", comment: "Search guidance title"),
                hint: hint,
                iconName: "info.circle.fill",
                duration: 6,
                isSearchToast: true
            )
            return
        case .stable(let stableSize) where stableSize > UInt64(BoundedFileReader.documentLimit):
            pendingSearchRequest = false
            pendingSearchRequestBoundToDocument = false
            clearSearchRequestBudget()
            showFailure(.search)
            showToast(
                message: NSLocalizedString("Search in FluxMarkdown", comment: "Search guidance title"),
                hint: ErrorFeedback.text(PreviewLimitNotice.revealGuidance),
                iconName: "info.circle.fill",
                duration: 6,
                isSearchToast: true
            )
            return
        case .unknown, .failed:
            // Never launch the host app for Find while the file size is unknown or previously failed;
            // run a bounded metadata-only recheck first so >32 MiB or unavailable files stay in Quick
            // Look while recovered volumes allow explicit Find retries cleanly (Q21-04, Q32-04, QS-05).
            pendingSearchRequest = false
            pendingSearchRequestBoundToDocument = false
            let deadline = ensureSearchRequestDeadline()
            let remainingBudget = deadline - ProcessInfo.processInfo.systemUptime
            guard remainingBudget > 0.01 else {
                activeSearchLaunchKey = nil
                clearSearchRequestBudget()
                previewFileSizeState = .failed
                previewSizeObservationEpoch &+= 1
                showSearchSizeCheckFailure(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)))
                return
            }
            let capturedDocGen = documentGeneration
            let capturedURL = currentURL
            let capturedReadEpoch = previewReadEpoch
            let capturedSizeEpoch = previewSizeObservationEpoch
            let capturedRevision = previewRevision
            let knownOriginallySymlink = currentURLOriginallySymlink
            let metadataLookup = metadataLookupForTesting
            searchLaunchToken &+= 1
            let recheckToken = searchLaunchToken
            activeSearchSizeRecheckToken = recheckToken
            activeSearchLaunchKey = coalesceKey
            let sizeProbe = searchSizeRecheckForTesting ?? readingLimitRecheckForTesting
            let timeoutSeconds = remainingBudget
            var settled = false
            let finishUnknownRecheck: (Result<UInt64, Error>) -> Void = { [weak self] res in
                guard !settled else { return }
                settled = true
                guard let self,
                      self.documentGeneration == capturedDocGen,
                      self.currentURL == capturedURL,
                      self.searchLaunchToken == recheckToken else { return }
                if self.activeSearchSizeRecheckToken == recheckToken {
                    self.activeSearchSizeRecheckToken = nil
                }
                // Q31-01 & QS-05: If a newer disk read or size observation arrived while this
                // `.unknown`/`.failed` lookup was in flight, accept `.stable` immediately or retry
                // within the original Find deadline & retry cap; otherwise settle with recovery!
                if self.previewReadEpoch != capturedReadEpoch || self.previewSizeObservationEpoch != capturedSizeEpoch {
                    if shouldRetrySearchAfterEpochChange() {
                        self.activeSearchLaunchKey = nil
                        self.pendingSearchRequest = true
                        self.pendingSearchRequestBoundToDocument = true
                        self.completePendingSearchRequest()
                    } else {
                        settleSupersededSearchAfterBudgetExhausted()
                    }
                    return
                }
                clearSearchRequestBudget()
                switch res {
                case .success(let freshSize):
                    self.previewFileSize = freshSize
                    // R45 F-04: Only cache `.stable(freshSize)` when the file monitor is actively
                    // running to invalidate subsequent size changes; after an unmonitored initial
                    // failure, treat this fresh size as valid for THIS launch attempt only so a
                    // file that later shrinks below 32 MiB (or grows above 32 MiB) is re-probed.
                    if self.pollingTimer != nil {
                        self.previewFileSizeState = .stable(freshSize)
                    } else {
                        self.previewFileSizeState = .unknown
                    }
                    self.previewSizeObservationEpoch &+= 1
                    if freshSize > UInt64(BoundedFileReader.documentLimit) {
                        self.activeSearchLaunchKey = nil
                        // R46 F-04: Pass explicit oversized verdict to the notice so unmonitored
                        // `.unknown` state never mismatches the Finder toast with "Open in FluxMarkdown".
                        self.showFailure(.search, isBeyondAppLimitOverride: true)
                        self.showToast(
                            message: NSLocalizedString("Search in FluxMarkdown", comment: "Search guidance title"),
                            hint: ErrorFeedback.text(PreviewLimitNotice.revealGuidance),
                            iconName: "info.circle.fill",
                            duration: 6,
                            isSearchToast: true
                        )
                    } else {
                        self.launchSearchInHost(
                            url: url,
                            placement: placement,
                            capturedDocGen: capturedDocGen,
                            capturedURL: capturedURL,
                            token: recheckToken
                        )
                    }
                case .failure(let error):
                    self.activeSearchLaunchKey = nil
                    self.previewFileSizeState = .failed
                    self.previewSizeObservationEpoch &+= 1
                    self.showSearchSizeCheckFailure(error)
                }
            }
            dispatchBoundedSearchSizeProbe(
                url: capturedURL,
                capturedDocGen: capturedDocGen,
                revision: capturedRevision,
                startReadEpoch: capturedReadEpoch,
                startSizeEpoch: capturedSizeEpoch,
                recheckToken: recheckToken,
                knownOriginallySymlink: knownOriginallySymlink,
                metadataLookup: metadataLookup,
                timeoutSeconds: timeoutSeconds,
                sizeProbe: sizeProbe,
                finish: finishUnknownRecheck
            )
            return
        case .stable:
            clearSearchRequestBudget()
            break
        }
        pendingSearchRequest = false
        pendingSearchRequestBoundToDocument = false
        let capturedDocGen = documentGeneration
        let capturedURL = currentURL
        searchLaunchToken &+= 1
        let token = searchLaunchToken
        launchSearchInHost(url: url, placement: placement, capturedDocGen: capturedDocGen, capturedURL: capturedURL, token: token)
    }

    private func launchSearchInHost(url: URL, placement: SearchWindowPlacement?, capturedDocGen: Int, capturedURL: URL, token: UInt64) {
        activeSearchLaunchToken = token
        // Q29-10: Bind the active coalescing key to the EXACT placement encoded in `url` so moving
        // the Quick Look panel while a size probe or host launch is in flight never suppresses a
        // fresh Command-F at the new window position.
        activeSearchLaunchKey = SearchLaunchCoalesceKey(
            docGen: capturedDocGen,
            url: capturedURL,
            placement: placement,
            revision: previewRevision,
            fileSize: previewFileSize,
            pausedFollow: requiresLiveSizeRecheckForHandoff
        )
        performSearchDocumentOpen(url) { [weak self] outcome in
            guard let self,
                  self.documentGeneration == capturedDocGen,
                  self.currentURL == capturedURL else { return }
            if self.activeSearchLaunchToken == token {
                self.activeSearchLaunchToken = nil
                self.activeSearchLaunchKey = nil
            }
            // Ignore late replies from superseded search attempts so an older failure can never
            // override a newer successful search launch (Q12-14).
            guard self.searchLaunchToken == token else { return }
            switch outcome {
            case .confirmed, .confirmedTrackingPending:
                self.removeSearchFailureNotices()
                if let searchToastToken = self.activeSearchToastToken {
                    self.activeSearchToastToken = nil
                    self.toastPresenter.dismiss(token: searchToastToken)
                }
            case .failed, .unconfirmedTimeout:
                // Keep sensitive document paths inside the authenticated XPC broker channel;
                // do not fall back to unauthenticated extensionContext.open(url).
                self.showSearchLaunchOutcome(outcome)
            }
        }
    }

    private func showSearchSizeCheckFailure(_ error: Error) {
        let nsError = error as NSError
        os_log("Search preflight size check failed (domain=%{public}@ code=%ld)", log: logger, type: .error, nsError.domain, nsError.code)
        if let searchLaunchFailureHandler { searchLaunchFailureHandler(); return }
        let incident = errorRegistry.nativeFailure(.search, error: error, stage: "preflight-size")
        let guidance = "Could not check this file's size for Search. Reload the preview or double-click the file and press ⌘F."
        let capturedDocGen = documentGeneration
        weak var mountedNotice: IncidentNotice?
        mountedNotice = IncidentNotice.attach(
            to: view,
            incident: incident,
            guidance: guidance,
            recoveryTitle: "Reload",
            recovery: { [weak self] in
                guard let self, self.documentGeneration == capturedDocGen else { return }
                mountedNotice?.removeFromSuperview()
                self.reloadFileManually()
            },
            dismissesOnRecovery: false
        )
        showToast(
            message: NSLocalizedString("Search in FluxMarkdown", comment: "Search guidance title"),
            hint: ErrorFeedback.text(guidance),
            iconName: "info.circle.fill",
            duration: 8,
            isSearchToast: true
        )
    }

    private func showSearchLaunchOutcome(_ outcome: SearchLaunchOutcome) {
        if outcome == .unconfirmedTimeout {
            os_log("Host did not confirm document search launch in time", log: logger, type: .default)
            if let searchLaunchFailureHandler { searchLaunchFailureHandler(); return }
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            // R42 F-20: Record timeout phase and distinct `search-open` stage so notice title,
            // accessibility label, and diagnostic payload announce an unconfirmed launch.
            let incident = errorRegistry.nativeFailure(.search, phase: .timeout, error: timeoutErr, stage: "search-open")
            let guidance = "FluxMarkdown did not confirm opening search in time. If the window does not appear, double-click the file and press ⌘F."
            let capturedURL = currentURL
            let capturedDocGen = documentGeneration
            weak var mountedNotice: IncidentNotice?
            mountedNotice = IncidentNotice.attach(
                to: view,
                incident: incident,
                guidance: guidance,
                recoveryTitle: PreviewLimitNotice.revealTitle,
                recovery: { [weak self] in
                    guard let self, let url = capturedURL, self.documentGeneration == capturedDocGen else { return }
                    mountedNotice?.removeFromSuperview()
                    self.fileRevealer(url)
                },
                dismissesOnRecovery: false
            )
            showToast(
                message: NSLocalizedString("Search in FluxMarkdown", comment: "Search guidance title"),
                hint: ErrorFeedback.text(guidance),
                iconName: "info.circle.fill",
                duration: 8,
                isSearchToast: true
            )
            return
        }
        os_log("Host also refused document search launch", log: logger, type: .error)
        if let searchLaunchFailureHandler { searchLaunchFailureHandler(); return }
        // Q35-14: Surface manual-open search guidance on the persistent notice rather than
        // falling back to "Check the search expression" when Command-F never opened Find.
        showFailure(.search, guidance: "Double-click the file, then press ⌘F to search.")
        showToast(
            message: NSLocalizedString("Search in FluxMarkdown", comment: "Search guidance title"),
            hint: NSLocalizedString("Double-click the file, then press ⌘F to search.", comment: "Search guidance after host refuses app launch"),
            iconName: "info.circle.fill", duration: 8, isSearchToast: true
        )
    }

    private func handleKeyDownEvent(_ event: NSEvent) -> NSEvent? {
        if QuickLookFindShortcut.matches(event) {
            requestSearch()
            return nil
        }
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        
        if flags == .command {
            switch event.charactersIgnoringModifiers {
            case "+", "=":
                os_log("🔵 Zoom In triggered", log: logger, type: .default)
                zoomIn()
                return nil
            case "-", "_":
                os_log("🔵 Zoom Out triggered", log: logger, type: .default)
                zoomOut()
                return nil
            case "0":
                os_log("🔵 Reset Zoom triggered", log: logger, type: .default)
                resetZoom()
                return nil
            case "r", "R":
                os_log("🔵 Reload File triggered", log: logger, type: .default)
                reloadFileManually()
                return nil
            default:
                break
            }
        } else if flags == [.command, .shift] {
            switch event.charactersIgnoringModifiers {
            case "+", "=":
                os_log("🔵 Zoom In triggered", log: logger, type: .default)
                zoomIn()
                return nil
            case "-", "_":
                os_log("🔵 Zoom Out triggered", log: logger, type: .default)
                zoomOut()
                return nil
            case "M", "m":
                os_log("🔵 Toggle View Mode triggered", log: logger, type: .default)
                toggleViewMode()
                return nil
            default:
                break
            }
        }
        
        return event
    }
    
    public override func performTextFinderAction(_ sender: Any?) {
        if QuickLookFindShortcut.isShowFindAction(sender) { requestSearch(); return }
        super.performTextFinderAction(sender)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleKeyDownEvent(event) == nil {
            os_log("🔵 performKeyEquivalent handled the event", log: logger, type: .default)
            return true
        }
        
        return super.performKeyEquivalent(with: event)
    }
    
    public override func keyDown(with event: NSEvent) {
        if handleKeyDownEvent(event) == nil {
            return
        }
        super.keyDown(with: event)
    }
    
    public func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        // Clear any session-only theme override on preview reuse so host updates take effect (S2-20).
        // Use the validated in-memory preference snapshot on the UI path and refresh disk asynchronously
        // so an unavailable preferences folder or malformed plist never blocks Quick Look before
        // installing this preparation and arming its document read deadline (Q22-15).
        sessionThemeOverride = nil
        documentGeneration += 1
        let capturedDocGen = documentGeneration
        let capturedPrepareVersion = prepareVersion.next()
        lastSubmittedRenderingPreferences = nil
        lastSubmittedRenderingDocGen = nil
        lastSubmittedRenderingPreferenceRevision = 0
        lastCommittedRenderingPreferences = nil
        lastCommittedRenderingDocGen = nil
        lastCommittedRenderingPreferenceRevision = 0
        fontSizeUpdateToken &+= 1
        inFlightFontSizeUpdate = nil
        fontSizeFallbackRetriedRevision = nil
        inFlightCapturedRenderingPreferences = nil
        inFlightCapturedRenderingDocGen = nil
        inFlightCapturedRenderingPreferenceRevision = 0
        latestRefreshedPreferencesForDoc = nil
        pendingPreferenceReRenderNeeded = false
        for probe in activePhysicalSearchSizeProbes { probe.detachWaiter() }
        activePhysicalSearchSizeProbes.removeAll()
        for probe in activePhysicalReadingLimitProbes { probe.detachWaiter() }
        activePhysicalReadingLimitProbes.removeAll()
        activeReadingLimitRecheckToken = nil
        activeReadingLimitRecheckKey = nil
        activeReadingOpenToken &+= 1
        activeReadingOpenKey = nil
        lastCommittedPreviewRevision = nil
        lastCommittedTailSnapshot = nil
        suppressedDeferredRevision = nil
        suppressedDeferredBaselineRevision = nil
        dismissedDeferredRevision = nil
        suppressedDeferredPreferenceRevision = nil
        dismissedDeferredPreferenceRevision = nil
        activeFollowTailAnalysis = nil
        let (observedPrefs, observedPrefRev) = appearancePreferences.observePreferenceChangesNonBlockingWithRevision { [weak self] refreshedPrefs, refreshedRev in
            self?.reconcileRefreshedPreferences(refreshedPrefs, revision: refreshedRev, forDocGen: capturedDocGen)
        }
        lastReconciledNativePreferenceRevision = observedPrefRev
        LocalizationManager.apply(languageCode: AppearancePreference.validatedUILanguage(observedPrefs["uiLanguage"] as? String))
        refreshLocalizedToolbarLabels()
        // Atomically install this preparation and detach any previous completion BEFORE invoking external
        // callbacks so a reentrant `preparePreviewOfFile` (A -> B -> C) can never lose C's handler (Q7-07).
        let supersededPrepare = pendingPrepare
        pendingPrepare = (version: capturedPrepareVersion, handler: handler)
        initialPreparationInFlight = true
        supersededPrepare?.handler(CocoaError(.userCancelled))
        guard documentGeneration == capturedDocGen, prepareVersion.isCurrent(capturedPrepareVersion) else {
            return
        }
        finishPendingManualReloads(outcome: .cancelled)
        guard documentGeneration == capturedDocGen, prepareVersion.isCurrent(capturedPrepareVersion) else {
            return
        }
        toastPresenter.dismiss()
        activeSearchToastToken = nil
        pendingFollowReloadAfterPrepare = false
        cancelPendingLegacyScrollFallback()
        pendingDeferredReadingRestoreDocGen = -1
        currentURLOriginallySymlink = nil
        currentDocumentCanonicalPath = nil
        committedDocumentCanonicalPath = nil
        pendingRenderCanonicalPath = nil
        currentDocumentCanonicalBaseDirectory = nil
        committedDocumentCanonicalBaseDirectory = nil
        pendingRenderCanonicalBaseDirectory = nil

        windowStartByte = 0; windowOmitsLeadingContent = false; windowEndByte = 0; windowStartLine = 0; windowStartLineUnknown = false; windowHasIncompleteTrailingSequence = false; scrollToTopAfterRender = false
        // QS-10: Reset working truncation flag & read limit alongside displayed state so a failed
        // next document never inherits the prior preview's 52pt inset or truncation banner on resize.
        previewIsTruncated = false; previewReadLimit = MarkdownPreviewPolicy.previewLimit
        displayedPreviewIsTruncated = false; displayedWindowStartByte = 0; displayedWindowOmitsLeadingContent = false; displayedWindowEndByte = 0; displayedWindowStartLine = 0; displayedWindowStartLineUnknown = false; displayedPreviewFileSize = 0; displayedReadLimit = MarkdownPreviewPolicy.previewLimit; displayedHasIncompleteTrailingSequence = false
        previewFileSize = 0
        windowObservedFileSize = 0
        previewFileSizeState = .unknown
        previewSizeObservationEpoch &+= 1
        activeReadingLimitRecheckToken = nil
        activeReadingLimitRecheckKey = nil
        activeReadingOpenToken &+= 1
        activeReadingOpenKey = nil
        activeSearchLaunchKey = nil
        activeSearchRequestDeadlineUptime = nil
        activeSearchSizeRecheckAttempts = 0
        failedImageResourceGeneration = nil
        incompleteImageAnalysisGeneration = nil
        lastPresentedReloadFailureSignature = nil
        suppressedAutoReloadFailureSignature = nil
        activeSearchSizeRecheckToken = nil
        unstableSearchRecheckAttempts = 0
        lastCommittedPreviewContent = nil
        lastCommittedWindowStartByte = 0
        lastCommittedWindowOmitsLeadingContent = false
        dismissedLimitIncidentKind = nil
        previewReadEpoch &+= 1
        fullScreenTransitionWindowID = nil
        committedShowCopyButtons = AppearancePreference.validatedBool(observedPrefs["showCopyButtons"], defaultValue: true)
        hasCommittedUsableRenderForCurrentDocument = false
        needsInitialRenderForCurrentDocument = false
        lastReloadFailureOriginatedFromTail = false
        hasUnresolvedReloadContentFailure = false
        failedContentRevision = nil
        failedContentOriginatedFromTail = false
        reloadContentRecoveryRetryRemaining = 0
        consecutiveReloadTimeouts = 0
        reloadStallBackoffUntilUptime = nil
        coalescedReloadPendingForPath = nil
        cancelRetiringPhysicalReadWait(outcome: .cancelled)
        followSuspendedByStatusProbeFailure = false
        pendingFollowStatusNoticeResolution = false
        legacyScrollSaveGate.invalidate()
        stagedCommittedSnapshot = nil
        cancelRenderTimeout()
        stopFollowing()
        stopFileMonitoring()
        clearRenderBusy()
        cancelActiveRead()
        retireFollowPollingState()
        activeSearchLaunchToken = nil
        searchLaunchToken &+= 1
        followState.reset()
        previewRevision = nil
        lastTailSnapshot = nil
        // Preserve an unbound early Cmd-F into the first file binding; retire requests from a prior document (S2-28).
        if pendingSearchRequestBoundToDocument {
            pendingSearchRequest = false
            pendingSearchRequestBoundToDocument = false
        }
        isSearchReady = false

        if isViewLoaded {
            applySelectedAppearanceToView()
            if rendererNeedsReload {
                cleanupWebView()
                rendererNeedsReload = false
                configureWebViewIfNeeded()
            } else if webView == nil {
                configureWebViewIfNeeded()
            } else if isWebViewLoaded {
                applyThemeToWebView()
            }
        }
        // Bind currentURL BEFORE creating any notice (such as missing rendererResources) so
        // recovery buttons always capture the active document URL (S5-05).
        self.currentURL = url
        if pendingSearchRequest {
            pendingSearchRequestBoundToDocument = true
        }
        // Pause active usage telemetry BEFORE hiding/clearing the surface so a failed re-prepare
        // of the same URL never keeps accumulating reading seconds on an error screen (S5-34).
        usage.rendering()
        usageReady = false
        // Immediately revoke previous document's image permissions, cancel diagram exports,
        // and reset the entire renderer surface (overlays, status, TOC, search, preview) and hide
        // the WebView until the new document renders so a failed switch never shows previous content.
        localSchemeHandler?.invalidateResources()
        activeImageResourceGeneration = 0
        dismissedImageFailureGeneration = nil
        diagramExportBridge.cancelAll()
        webView?.isHidden = true
        webView?.evaluateJavaScript(
            "window.resetDocumentSurface ? window.resetDocumentSurface() : (window.invalidateRender && window.invalidateRender());",
            completionHandler: nil
        )
        let newScope = errorRegistry.beginDocument()
        activeCopyGeneration = newScope
        let docToken = UUID()
        currentNoticeDocumentToken = docToken
        if isViewLoaded {
            IncidentNotice.setDocumentToken(docToken, for: view)
        }
        removeAllIncidentNotices(preserveRendererResources: rendererBundleSchemeHandler == nil)
        if isViewLoaded && rendererBundleSchemeHandler == nil {
            showFailure(.rendererResources)
        }
        os_log("🔵 preparePreviewOfFile called for: %{private}@", log: logger, type: .default, url.path)
        renderVersion.next()
        fileReadVersion.next()
        pendingMarkdown = nil
        prevMarkdown = nil
        previewHasUnreadableImages = false
        unreadableImageCause = nil
        updateTruncationNotice(false)
        updateFollowButton()
        diagnosticAttempt = UUID()
        logDiagnosticStage(.prepared)
        if isWebViewLoaded { logDiagnosticStage(.handshake) }
        usage.attach(view, document: url)
        
        stopSecurityScopedAccessIfNeeded()
        securityScopedURL = url
        isSecurityScopedAccessActive = url.startAccessingSecurityScopedResource()
        os_log("Security-scope activation: %{public}@ (actual file read determines access)", log: logger, type: .debug, isSecurityScopedAccessActive ? "activated" : "not-activated")
        
        logScreenEnvironment(context: "preparePreviewOfFile-ENTRY")
        
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.documentGeneration == capturedDocGen,
                  self.prepareVersion.isCurrent(capturedPrepareVersion),
                  self.currentURL == url,
                  let activeWebView = self.webView else {
                if self.prepareVersion.isCurrent(capturedPrepareVersion) {
                    self.pendingSearchRequest = false
                    self.pendingSearchRequestBoundToDocument = false
                }
                self.finishPendingPrepare(CocoaError(.userCancelled), forVersion: capturedPrepareVersion)
                return
            }

            self.logScreenEnvironment(context: "preparePreviewOfFile-ASYNC-START")

            let savedZoom = NativeMagnifyingWebView.initialReadingZoom(from: self.appearancePreferences)
            if self.isWebViewLoaded {
                self.pendingZoomToApplyAfterHandshake = nil
                activeWebView.applyHydratedGlobalZoom(savedZoom)
            } else {
                self.pendingZoomToApplyAfterHandshake = savedZoom
                activeWebView.adoptReadingZoom(savedZoom)
            }
            os_log("🔵 Restored readingZoom to %.2f for new file preview", log: self.logger, type: .debug, savedZoom)

            // Reset tracking to prevent capturing layout thrashing during display switching.
            // This is necessary because when QuickLook switches displays or reuses the view controller,
            // transient layout passes with incorrect sizes may occur.
            self.startResizeTracking()

            if Self.shouldClearInvalidPersistedSize(self.appearancePreferences.quickLookSize) {
                os_log("🔵 Auto-clearing invalid persisted size: %.0f x %.0f",
                       log: self.logger, type: .default,
                       self.appearancePreferences.quickLookSize?.width ?? 0,
                       self.appearancePreferences.quickLookSize?.height ?? 0)
                self.appearancePreferences.quickLookSize = nil
            }

            if let clampedSize = Self.clampPersistedSizeForRestore(self.appearancePreferences.quickLookSize) {
                let targetScreen = self.getTargetScreen()
                let constrainedSize = self.constrainSizeToScreen(clampedSize, screen: targetScreen)
                os_log("🔵 Re-applying saved size: %.0f x %.0f (constrained to %.0f x %.0f)",
                       log: self.logger, type: .debug,
                       clampedSize.width, clampedSize.height,
                       constrainedSize.width, constrainedSize.height)
                self.preferredContentSize = NSSize(width: constrainedSize.width, height: constrainedSize.height)
                self.logScreenEnvironment(context: "preparePreviewOfFile-AFTER-SET-SIZE")
            }
            
            self.applySelectedAppearanceToView()
            self.updateThemeButtonState()
            
            let limit = MarkdownPreviewPolicy.readLimit(for: url)
            let prepareReadCancel = ReadCancellationToken()
            self.activePrepareReadCancellation?.cancel()
            self.activePrepareReadCancellation = prepareReadCancel
            let capturedAttempt = self.diagnosticAttempt
            let capturedProbeToken = QuickLookProbeEvidence.token(for: url) ?? "none"
            let prepareReader = self.prepareFileReaderForTesting
            let prepareReaderWithPolicy = self.prepareFileReaderWithPolicyForTesting
            let metadataLookup = self.metadataLookupForTesting
            // Arm a cancellable deadline as soon as the background file read acquires ownership
            // so a disconnected volume after handshake cannot hang preparation indefinitely (Q12-04).
            self.cancelPrepareReadTimeout()
            self.cancelPendingPrepareSlotWait()
            let prepareSlotKey = url.standardizedFileURL.path
            let prepareTracker = self.physicalPrepareTracker
            var activePrepareSlotToken: PhysicalReloadSlotTracker.SlotToken?

            let prepareTimeout = self.fileReadTimeoutIntervalForTesting ?? self.fileReadTimeoutInterval
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self,
                      self.documentGeneration == capturedDocGen,
                      self.prepareVersion.isCurrent(capturedPrepareVersion),
                      self.currentURL == url else { return }
                self.prepareReadTimeoutWorkItem = nil
                self.cancelPendingPrepareSlotWait()
                if let token = activePrepareSlotToken {
                    if self.activePrepareSlotToken === token {
                        self.activePrepareSlotToken = nil
                        self.activePrepareSlotTracker = nil
                    }
                    prepareTracker.markTimedOut(token)
                }
                prepareReadCancel.cancel()
                if self.activePrepareReadCancellation === prepareReadCancel {
                    self.activePrepareReadCancellation = nil
                }
                let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                self.logDiagnosticStage(.fileReadFailed, error: timeoutErr)
                // Mark the initial size check as failed on prepare timeout so Find cannot bypass
                // the 32 MiB host size guard (Q21-04).
                self.previewFileSizeState = .failed
                self.pendingSearchRequest = false
                self.pendingSearchRequestBoundToDocument = false
                self.stopFollowing()
                self.finishPendingManualReloads(outcome: .failed)
                self.showFailure(.fileRead, error: timeoutErr)
                // Retire A's prepareVersion BEFORE invoking its external completion handler so a
                // synchronous re-entry for preview B is never invalidated when A's handler returns (Q13-07).
                _ = self.prepareVersion.next()
                self.finishPendingPrepare(nil, forVersion: capturedPrepareVersion)
            }
            self.prepareReadTimeoutWorkItem = timeoutItem
            DispatchQueue.main.asyncAfter(deadline: .now() + prepareTimeout, execute: timeoutItem)

            func runBoundedPrepareWork(slotToken: PhysicalReloadSlotTracker.SlotToken) {
                guard !prepareReadCancel.isCancelled,
                      self.documentGeneration == capturedDocGen,
                      self.prepareVersion.isCurrent(capturedPrepareVersion),
                      self.currentURL == url else {
                    prepareTracker.release(slotToken)
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    defer { prepareTracker.release(slotToken) }
                    // Check cancellation BEFORE each metadata/file operation so superseded Finder
                    // selections never pile up stalled lstat/realpath/read workers (Q22-11).
                    if prepareReadCancel.isCancelled { return }
                    let meta: (isSymlink: Bool, canonicalPath: String)
                    if let metadataLookup {
                        meta = metadataLookup(url)
                    } else {
                        let isSym = PreviewFileReader.isSymbolicLink(at: url)
                        if prepareReadCancel.isCancelled { return }
                        meta = (isSym, ReadingJourneyStore.path(url))
                    }
                    if prepareReadCancel.isCancelled { return }
                    let rejectSymlink = !meta.isSymlink
                    // Preserve the initial symlink observation for this document before starting the
                    // potentially slow content read so a read timeout does not make later Reload reject
                    // an originally selected symbolic link (Q13-16). Keep canonical path bound strictly
                    // to the opened snapshot rather than pre-publishing a pre-open symlink target (R42 F-01).
                    DispatchQueue.main.async { [weak self] in
                        guard let self,
                              self.documentGeneration == capturedDocGen,
                              self.currentURL == url else { return }
                        self.currentURLOriginallySymlink = meta.isSymlink
                    }
                    // Retry boundedly within the same deadline when the file changes mid-read, using
                    // the sampled symlink policy on the initial open as well as retries (Q22-05), and
                    // REJECTING a final unverified/unstable snapshot instead of publishing torn text (Q22-03).
                    var lastObservedUnstableSize: UInt64?
                    var resolvedCanonicalPath = meta.canonicalPath
                    var resolvedCanonicalBaseDirectory: URL? = nil
                    let result = Result<PreviewFileReader.Snapshot, Error> {
                        for _ in 0..<3 {
                            if prepareReadCancel.isCancelled { throw CocoaError(.userCancelled) }
                            let parentDirURL = url.deletingLastPathComponent()
                            let preReadParentIdentity = meta.isSymlink ? BoundedFileReader.revision(at: parentDirURL)?.identity : nil
                            let preReadParentCanonical = meta.isSymlink ? parentDirURL.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL : nil
                            let snap: PreviewFileReader.Snapshot
                            do {
                                if let prepareReaderWithPolicy {
                                    snap = try prepareReaderWithPolicy(url, limit, rejectSymlink, { prepareReadCancel.isCancelled })
                                } else if let prepareReader {
                                    snap = try prepareReader(url, limit, { prepareReadCancel.isCancelled })
                                } else {
                                    snap = try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSymlink, shouldCancel: { prepareReadCancel.isCancelled })
                                }
                            } catch let unstableDecode as PreviewFileReader.UnstableDecodeError {
                                // R46 F-03: Preserve detected mid-read file replacement when strict
                                // decoding failed on the old torn bytes, retrying within the
                                // bounded loop and falling back to monitoring if still unstable.
                                lastObservedUnstableSize = max(lastObservedUnstableSize ?? 0, unstableDecode.observedSize)
                                continue
                            }
                            if !snap.changedDuringRead {
                                // R42 F-01 & R43 F-05: Bind canonical path AND image base directory
                                // strictly to the opened descriptor (`F_GETPATH`), or for a leaf
                                // symlink verify its parent directory identity remained stable
                                // across the read so text and images always match one directory.
                                if let fdCanonical = snap.canonicalPath {
                                    resolvedCanonicalPath = fdCanonical
                                } else {
                                    resolvedCanonicalPath = metadataLookup?(url).canonicalPath ?? ReadingJourneyStore.path(url)
                                }
                                if meta.isSymlink {
                                    let postReadParentIdentity = BoundedFileReader.revision(at: parentDirURL)?.identity
                                    if preReadParentIdentity != postReadParentIdentity {
                                        lastObservedUnstableSize = max(snap.size, snap.observedPostReadSize ?? snap.size)
                                        continue
                                    }
                                    resolvedCanonicalBaseDirectory = preReadParentCanonical
                                } else {
                                    resolvedCanonicalBaseDirectory = URL(fileURLWithPath: resolvedCanonicalPath)
                                        .deletingLastPathComponent()
                                        .standardizedFileURL
                                }
                                return snap
                            }
                            lastObservedUnstableSize = max(snap.size, snap.observedPostReadSize ?? snap.size)
                        }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
                    }
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if self.activePrepareSlotToken === slotToken {
                            self.activePrepareSlotToken = nil
                            self.activePrepareSlotTracker = nil
                        }
                        if self.activePrepareReadCancellation === prepareReadCancel {
                            self.activePrepareReadCancellation = nil
                            self.cancelPrepareReadTimeout()
                        }
                        guard !prepareReadCancel.isCancelled,
                              self.documentGeneration == capturedDocGen,
                              self.prepareVersion.isCurrent(capturedPrepareVersion),
                              self.currentURL == url,
                              self.webView != nil else {
                            if self.prepareVersion.isCurrent(capturedPrepareVersion) {
                                self.pendingSearchRequest = false
                                self.pendingSearchRequestBoundToDocument = false
                            }
                            self.finishPendingPrepare(CocoaError(.userCancelled), forVersion: capturedPrepareVersion)
                            return
                        }
                        self.currentURLOriginallySymlink = meta.isSymlink
                        self.currentDocumentCanonicalPath = resolvedCanonicalPath
                        self.currentDocumentCanonicalBaseDirectory = resolvedCanonicalBaseDirectory
                        switch result {
                        case .success(let snapshot):
                            self.logDiagnosticStage(.fileRead)
                            self.pendingMarkdown = snapshot.content
                            self.needsInitialRenderForCurrentDocument = true
                            self.applyWindow(snapshot, limit: limit)
                            os_log(
                                "FluxQuickLookTruncation token=%{public}@ attempt=%{public}@ truncated=%{public}@ readLimit=%llu fileSize=%llu",
                                log: self.logger,
                                type: .default,
                                capturedProbeToken,
                                capturedAttempt.uuidString,
                                snapshot.isTruncated ? "true" : "false",
                                UInt64(limit),
                                snapshot.size
                            )
                            self.previewHasUnreadableImages = false
                            self.updateTruncationNotice(snapshot.isTruncated)
                            // Drain any early Command-F once a stable file size is known and before external prepare completion (Q11-03, Q13-08).
                            if !snapshot.changedDuringRead {
                                self.completePendingSearchRequest(allowWhilePreparing: true)
                            }
                            self.finishPendingPrepare(nil, forVersion: capturedPrepareVersion)
                            // Recheck ownership after external completion callback returns in case Quick Look
                            // immediately switched documents or dismissed the preview (Q7-07).
                            guard self.documentGeneration == capturedDocGen,
                                  self.prepareVersion.isCurrent(capturedPrepareVersion),
                                  self.currentURL == url,
                                  self.webView != nil else {
                                return
                            }
                            self.startFileMonitoring()
                            let queuedReloads = self.pendingReloadCompletionsAfterPrepare
                            self.pendingReloadCompletionsAfterPrepare.removeAll()
                            let wantsEarlyFollow = self.pendingFollowReloadAfterPrepare || self.followState.enabled
                            self.pendingFollowReloadAfterPrepare = false
                            if wantsEarlyFollow {
                                self.startPollingTimer()
                                self.reloadFromDisk(force: true) { ok in
                                    for cb in queuedReloads { cb(ok) }
                                }
                            } else if !queuedReloads.isEmpty {
                                self.reloadFromDisk(force: true) { ok in
                                    for cb in queuedReloads { cb(ok) }
                                }
                            } else if snapshot.changedDuringRead && self.pendingSearchRequest {
                                self.reloadFromDisk(force: false)
                            } else if self.isWebViewLoaded {
                                self.renderCurrentMode()
                            }
                        case .failure(let error):
                            let nsError = error as NSError
                            self.logDiagnosticStage(.fileReadFailed, error: error)
                            os_log("Failed to read preview (domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                            if let unstableSize = lastObservedUnstableSize {
                                self.previewFileSize = unstableSize
                                self.previewFileSizeState = .unstable(lastObserved: unstableSize)
                            } else {
                                self.previewFileSizeState = .failed
                            }
                            self.pendingSearchRequest = false
                            self.pendingSearchRequestBoundToDocument = false
                            // Stop early Follow queued during initial preparation so button & JS never stay stuck following (S5-11).
                            self.stopFollowing()
                            self.finishPendingManualReloads(outcome: .failed)
                            self.showFailure(.fileRead, error: error)
                            self.finishPendingPrepare(nil, forVersion: capturedPrepareVersion)
                            // Keep monitoring alive on unstable-read rejection so a later stable revision recovers (Q22-03).
                            if lastObservedUnstableSize != nil,
                               self.documentGeneration == capturedDocGen,
                               self.prepareVersion.isCurrent(capturedPrepareVersion),
                               self.currentURL == url {
                                self.startFileMonitoring()
                            }
                        }
                    }
                }
            }

            func enqueuePrepareSlotWaiter() {
                guard !prepareReadCancel.isCancelled,
                      self.documentGeneration == capturedDocGen,
                      self.prepareVersion.isCurrent(capturedPrepareVersion),
                      self.currentURL == url else { return }
                if let token = prepareTracker.tryAcquireToken(pathKey: prepareSlotKey) {
                    activePrepareSlotToken = token
                    self.activePrepareSlotToken = token
                    self.activePrepareSlotTracker = prepareTracker
                    runBoundedPrepareWork(slotToken: token)
                    return
                }
                // R58 Q-03: Fail fast with bounded admission exhaustion when both the stalled
                // quarantine and reserve lane are occupied by timed-out workers.
                if prepareTracker.isAdmissionExhausted {
                    self.cancelPrepareReadTimeout()
                    self.cancelPendingPrepareSlotWait()
                    prepareReadCancel.cancel()
                    if self.activePrepareReadCancellation === prepareReadCancel {
                        self.activePrepareReadCancellation = nil
                    }
                    let exhaustedErr = NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
                    self.logDiagnosticStage(.fileReadFailed, error: exhaustedErr)
                    self.previewFileSizeState = .failed
                    self.pendingSearchRequest = false
                    self.pendingSearchRequestBoundToDocument = false
                    self.stopFollowing()
                    self.finishPendingManualReloads(outcome: .failed)
                    self.showFailure(.fileRead, error: exhaustedErr)
                    _ = self.prepareVersion.next()
                    self.finishPendingPrepare(nil, forVersion: capturedPrepareVersion)
                    return
                }
                // Bounded admission with repeated re-registration on slot contention until
                // admitted, cancelled, or timed out by the prepare deadline (Q22-11, Q23-04).
                let waiterID = UUID()
                self.pendingPrepareSlotWaiterID = waiterID
                self.pendingPrepareSlotWaitTracker = prepareTracker
                prepareTracker.addCapacityWaiter(id: waiterID, pathKey: prepareSlotKey) { [weak self] in
                    guard let self, self.pendingPrepareSlotWaiterID == waiterID else { return }
                    self.pendingPrepareSlotWaiterID = nil
                    self.pendingPrepareSlotWaitTracker = nil
                    enqueuePrepareSlotWaiter()
                }
            }
            enqueuePrepareSlotWaiter()
        }
    }
    
    /// With `appended`, sends only text added to a followed document of `baseLength` UTF-16 units;
    /// the renderer asks for a full render when its retained source differs (capped to 1 retry from
    /// an incremental request so full-render fallbacks never loop indefinitely; Q22-17).
    private func renderPendingMarkdown(
        appending appended: String? = nil,
        toLength baseLength: Int = 0,
        isFallbackFromAppend: Bool = false,
        isAutomaticFollowTail: Bool = false,
        followSession: UUID? = nil,
        previousRevisionForPauseRestore: PreviewFileRevision? = nil,
        previousTailSnapshotForPauseRestore: PreviewFileReader.Snapshot? = nil,
        previousPendingContentForPauseRestore: String? = nil,
        completion: ((QuickLookReloadOutcome) -> Void)? = nil
    ) {
        guard let rawContent = pendingMarkdown else {
            clearRenderBusy()
            completion?(.failed)
            os_log("🟡 renderPendingMarkdown called but pendingMarkdown is nil", log: logger, type: .debug)
            return
        }
        
        guard isWebViewLoaded, let activeWebView = webView else {
            clearRenderBusy()
            if rendererBundleSchemeHandler == nil {
                completion?(.failed)
            } else if let completion {
                pendingHandshakeReloadCompletions.append(completion)
            }
            os_log("🟡 renderPendingMarkdown called but WebView not ready (handshake pending), queuing...", log: logger, type: .debug)
            return
        }

        let capturedURL = self.currentURL
        let capturedDocGen = self.documentGeneration
        let capturedWebViewEpoch = self.webViewEpoch
        weak var originatingWebView = activeWebView
        let isStandaloneMermaid = capturedURL?.pathExtension.lowercased() == "mmd"
        let content = WebRendererHost.prepareRenderContent(rawContent, for: capturedURL, isSourceView: false)
        let effectiveAppended: String? = isStandaloneMermaid ? nil : appended

        activeWebView.evaluateJavaScript("window.clearDiffMarks && window.clearDiffMarks();", completionHandler: nil)
        os_log("🔵 renderPendingMarkdown called with content length: %d", log: logger, type: .debug, content.count)
        
        let capturedRenderVersion = renderVersion.next()
        activeRenderBusyToken = capturedRenderVersion
        needsInitialRenderForCurrentDocument = false

        guard let contentData = try? JSONSerialization.data(withJSONObject: [effectiveAppended ?? content], options: []),
              let contentJsonArray = String(data: contentData, encoding: .utf8) else {
            clearRenderBusy(token: capturedRenderVersion)
            stopFollowing()
            completion?(.failed)
            os_log("🔴 Failed to encode content to JSON", log: self.logger, type: .error)
            return
        }
        
        let safeContentArg = String(contentJsonArray.dropFirst().dropLast())
        
        if capturedURL == nil {
            unreadableImageCause = nil
            activeImageResourceGeneration = 0
            localSchemeHandler?.invalidateResources()
        }

        let capturedPrevMarkdown = self.prevMarkdown.map { WebRendererHost.prepareRenderContent($0, for: capturedURL, isSourceView: false) }
        let capturedPreviewMode = self.currentPreviewMode
        let (prefSnapshot, capturedPrefRevision) = appearancePreferences.cachedSharedSnapshotWithRevision()
        reconcileNativePreferenceLabelsIfNeeded(from: prefSnapshot, revision: capturedPrefRevision)
        let capturedBaseFontSize = AppearancePreference.validatedBaseFontSize(prefSnapshot["baseFontSize"])
        let capturedFinderFontSize = AppearancePreference.validatedFinderPaneFontSize(prefSnapshot["finderPaneFontSize"])
        let capturedFontSize: Double = (capturedPreviewMode == .compact)
            ? capturedFinderFontSize
            : capturedBaseFontSize
        let capturedPreferences = WebRendererHost.RenderingPreferences(fromSnapshot: prefSnapshot, fontSizeOverride: capturedFontSize)
        self.inFlightCapturedRenderingPreferences = capturedPreferences
        self.inFlightCapturedRenderingDocGen = capturedDocGen
        self.inFlightCapturedRenderingPreferenceRevision = capturedPrefRevision
        self.prevMarkdown = nil
        usage.rendering()
        usageReady = false
        let capturedTruncated = previewIsTruncated
        let capturedWindowEnd = windowEndByte
        let capturedFileSize = windowObservedFileSize
        let capturedReadLimit = previewReadLimit
        let capturedHasIncompleteTrailing = windowHasIncompleteTrailingSequence
        let capturedPreviewRevision = previewRevision
        let capturedTailSnapshot = lastTailSnapshot
        let capturedFollowCapability = followEligible
        let capturedWindowStart = windowStartByte
        let capturedWindowOmitsLeadingContent = windowOmitsLeadingContent
        let capturedWindowLine = windowStartLine
        let capturedWindowLineUnknown = windowStartLineUnknown
        let capturedCanOpenInHostApp = !isObservedBeyondAppLimit
        let suppressTailReadingSave = showsTailWindow || followState.enabled
        // Snapshot ReadingJourney options using the already-resolved canonical path (ZERO main-thread
        // symlink resolution, Q12-12); if unavailable yet, resolve off-main inside the detached Task.
        let capturedCanonicalPath = self.pendingRenderCanonicalPath ?? self.currentDocumentCanonicalPath
        let capturedCanonicalBaseDirectory = self.pendingRenderCanonicalBaseDirectory ?? self.currentDocumentCanonicalBaseDirectory
        let capturedOriginallySymlink = self.currentURLOriginallySymlink
        let capturedReadingOptions: [String: Any]? = (!suppressTailReadingSave)
            ? capturedCanonicalPath.map { ReadingJourneyBridge.options(canonicalPath: $0) }
            : nil
        let renderVersionCounter = self.renderVersion
        let beforeAnalysisComplete = self.beforeImageAnalysisCompleteForTesting
        let metadataLookup = self.metadataLookupForTesting

        // Release the caller completion closure as soon as it settles so a cancelled GCD
        // DispatchWorkItem waiting in the timer queue never retains caller captures (Q7-02, Q12-04).
        var pendingCompletion: ((QuickLookReloadOutcome) -> Void)? = completion
        let settleCompletionOnce: (QuickLookReloadOutcome) -> Void = { outcome in
            guard let cb = pendingCompletion else { return }
            pendingCompletion = nil
            cb(outcome)
        }

        // Arm a cancellable deadline covering background image analysis before JS render starts
        // so stalled image metadata on a disconnected volume never leaves Quick Look stuck busy
        // and preserves readable text rendering on a resource-only deadline (Q12-04, Q22-28).
        let analysisCancelToken = ReadCancellationToken()
        self.cancelImageAnalysisTimeout()
        self.activeImageAnalysisCancelToken = analysisCancelToken
        self.activeFollowTailAnalysis = followSession.map { (renderVersion: capturedRenderVersion, followSession: $0) }
        let analysisTimeout = self.imageAnalysisTimeoutIntervalForTesting ?? self.imageAnalysisTimeoutInterval
        self.imageAnalysisOutcomeSettlement = { [weak self] outcome in
            if self?.activeFollowTailAnalysis?.renderVersion == capturedRenderVersion {
                self?.activeFollowTailAnalysis = nil
            }
            settleCompletionOnce(outcome)
        }

        let probeInfo = effectiveAppended == nil ? capturedURL.flatMap { QuickLookProbeEvidence.probeInfo(for: $0) } : nil
        let probeToken = probeInfo?.token
        let probeNonce = probeInfo?.nonce
        // Strict Markdown self-test fixture verification applies ONLY to nonce-bearing Markdown
        // self-test probes; ordinary `.tsv` / non-nonce diagnostic probes still log stages and reveal normally (Q10-09).
        let requiresSelfTestFixtureVerification = probeNonce != nil && capturedURL?.pathExtension.lowercased() == "md"
        // R46 F-07: Keep the main-thread check to a cheap O(N) markup hint and move full
        // destination classification off-main under the bounded analysis deadline & cancellation token.
        let isMarkdownForImages = FeedbackDocumentFormat.infer(from: capturedURL) == .markdown
        let stripLeadingFrontMatterForImages = capturedWindowStart == 0 && !capturedWindowLineUnknown
        let hasImageMarkupHint = (capturedURL != nil)
            && MarkdownImageDataCollector.hasImageMarkupHint(in: content, isMarkdownSource: isMarkdownForImages)
        final class ClassificationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: MarkdownImageDataCollector.LocalImageCandidateClassification
            init(_ initial: MarkdownImageDataCollector.LocalImageCandidateClassification) {
                self.value = initial
            }
            func set(_ next: MarkdownImageDataCollector.LocalImageCandidateClassification) {
                lock.lock(); value = next; lock.unlock()
            }
            func get() -> MarkdownImageDataCollector.LocalImageCandidateClassification {
                lock.lock(); defer { lock.unlock() }; return value
            }
        }
        let classificationBox = ClassificationBox(hasImageMarkupHint ? .inconclusive : .none)
        var didSubmitToWebView = false

        let submitPreparedRenderOnMain: @MainActor (
            _ preparedOptions: [String: Any],
            _ imageAnalysis: MarkdownImageDataCollector.AnalysisResult?,
            _ resolvedCanonicalPath: String?,
            _ resolvedCanonicalBaseDirectory: URL?,
            _ resourceAnalysisTimedOut: Bool
        ) -> Void = { [weak self, weak originatingWebView] preparedOptions, imageAnalysis, resolvedCanonicalPath, resolvedCanonicalBaseDirectory, resourceAnalysisTimedOut in
            guard !didSubmitToWebView else { return }
            guard let self,
                  self.documentGeneration == capturedDocGen,
                  self.webViewEpoch == capturedWebViewEpoch,
                  self.renderVersion.isCurrent(capturedRenderVersion),
                  self.currentURL == capturedURL,
                  let currentWebView = self.webView,
                  currentWebView === originatingWebView else {
                self?.clearRenderBusy(token: capturedRenderVersion)
                settleCompletionOnce(.cancelled)
                return
            }
            didSubmitToWebView = true
            if self.activeFollowTailAnalysis?.renderVersion == capturedRenderVersion {
                self.activeFollowTailAnalysis = nil
            }
            self.cancelImageAnalysisTimeout(settlementOutcome: nil)
            // Recheck Follow session ownership for ALL Follow-owned tail renders (both forced
            // Start/Resume and automatic polls) before submitting JS, and keep pause preservation
            // scoped to automatic updates (Q24-03, Q28-03, Q28-09).
            if let followSession {
                guard self.followState.enabled, self.followState.session == followSession else {
                    self.restoreCommittedDisplayStateAfterCancelledUpdate()
                    self.clearRenderBusy(token: capturedRenderVersion)
                    settleCompletionOnce(.cancelled)
                    return
                }
            }
            if isAutomaticFollowTail {
                if self.followState.paused {
                    self.restorePausedFollowPreviewState(
                        revision: previousRevisionForPauseRestore,
                        tailSnapshot: previousTailSnapshotForPauseRestore,
                        pendingContent: previousPendingContentForPauseRestore,
                        markWaitingInSession: followSession
                    )
                    self.clearRenderBusy(token: capturedRenderVersion)
                    settleCompletionOnce(.cancelled)
                    return
                }
            }
            if self.currentDocumentCanonicalPath == nil, let resolvedCanonicalPath {
                self.currentDocumentCanonicalPath = resolvedCanonicalPath
            }
            if self.currentDocumentCanonicalBaseDirectory == nil, let resolvedCanonicalBaseDirectory {
                self.currentDocumentCanonicalBaseDirectory = resolvedCanonicalBaseDirectory
            }
            // Reconcile the proposed feedback scope against the CURRENT committed DOM right before
            // submitting JS so an intervening `domCommitted` during async image analysis (e.g. A -> B -> A)
            // allocates a fresh staged scope for the returning revision instead of reusing stale A (Q8-01).
            let isSameDocumentReload = effectiveAppended == nil && self.lastCommittedPreviewContent != nil
            let feedbackGeneration: String
            if effectiveAppended == nil,
               let previousCommitted = self.lastCommittedPreviewContent,
               (!Self.contentBytesEqual(previousCommitted, rawContent)
                || self.lastCommittedWindowStartByte != capturedWindowStart
                || self.lastCommittedWindowOmitsLeadingContent != capturedWindowOmitsLeadingContent
                || self.lastSubmittedRenderingPreferences != capturedPreferences
                || self.lastCommittedRenderingPreferences != capturedPreferences
                || self.errorRegistry.hasStagedScope) {
                feedbackGeneration = self.errorRegistry.stageDocument()
            } else {
                feedbackGeneration = self.errorRegistry.scope.uuidString
            }
            self.lastSubmittedRenderingPreferences = capturedPreferences
            self.lastSubmittedRenderingDocGen = capturedDocGen
            self.lastSubmittedRenderingPreferenceRevision = capturedPrefRevision
            self.fontSizeUpdateToken &+= 1
            self.inFlightFontSizeUpdate = nil
            self.fontSizeFallbackRetriedRevision = nil
            // If a NEWER off-main preference refresh landed while this render was still analyzing
            // images (including text-only timeout fallbacks), schedule ONE corrective render once
            // ready — comparing monotonic snapshot revisions so an older callback never loops (Q25-03, Q26-01).
            if let latest = self.latestRefreshedPreferencesForDoc,
               latest.docGen == capturedDocGen,
               latest.revision > capturedPrefRevision {
                let latestBaseFont = AppearancePreference.validatedBaseFontSize(latest.prefs["baseFontSize"])
                let latestFinderFont = AppearancePreference.validatedFinderPaneFontSize(latest.prefs["finderPaneFontSize"])
                let latestFontSize: Double = (capturedPreviewMode == .compact) ? latestFinderFont : latestBaseFont
                let latestRendering = WebRendererHost.RenderingPreferences(fromSnapshot: latest.prefs, fontSizeOverride: latestFontSize)
                if latestRendering != capturedPreferences {
                    self.pendingPreferenceReRenderNeeded = true
                }
            }
            // Resolve current effective theme on MainActor right before submitting JS so a user
            // theme toggle or macOS appearance change during async image analysis is never reverted (S5-06).
            var finalOptions = preparedOptions
            finalOptions["theme"] = self.currentThemeString()
            finalOptions["appearanceMode"] = self.effectiveAppearanceMode.rawValue
            finalOptions["documentGeneration"] = feedbackGeneration
            if followSession != nil {
                finalOptions["followSessionRender"] = true
            }
            if isAutomaticFollowTail {
                finalOptions["followAutomaticUpdate"] = true
            }
            // R60 Q-F01: Re-query ReadingJourneyStore right before JS submission so a snapshot
            // hydrated during async preparation is applied directly instead of being lost and
            // overwritten by an automatic top-of-page post-render save.
            if finalOptions["readingState"] == nil,
               !suppressTailReadingSave,
               self.userInteractedReadingDocGen != capturedDocGen,
               self.appliedReadingSnapshotDocGen != capturedDocGen,
               currentWebView.userZoomRevision == self.renderStartUserZoomRevisionForReading,
               let latestPath = resolvedCanonicalPath ?? self.committedDocumentCanonicalPath ?? self.currentDocumentCanonicalPath,
               let latestSnapshot = ReadingJourneyStore.shared.state(canonicalPath: latestPath) {
                finalOptions["readingState"] = latestSnapshot.object
            }
            let capturedZoomRevForSnapshot = currentWebView.userZoomRevision
            let submittedSnapshotZoom: Double? = (finalOptions["readingState"] as? [String: Any])?["zoom"] as? Double
            if finalOptions["readingState"] != nil {
                self.appliedReadingSnapshotDocGen = capturedDocGen
                self.legacyScrollFallbackResolvedDocGen = capturedDocGen
                self.pendingDeferredReadingRestoreDocGen = -1
                self.cancelPendingLegacyScrollFallback()
            } else {
                self.renderStartUserZoomRevisionForReading = capturedZoomRevForSnapshot
                // Forward Quick Look's validated zoom in render options so a fresh document render
                // cancelling a queued RAF never drops saved zoom back to 100% (Q15-06).
                let desiredZoomCG = self.pendingZoomToApplyAfterHandshake
                    ?? currentWebView.readingZoom
                let desiredZoom = Double(desiredZoomCG)
                if desiredZoom.isFinite && desiredZoom > 0 {
                    finalOptions["initialZoom"] = desiredZoom
                }
            }
            guard let optionsData = try? JSONSerialization.data(withJSONObject: finalOptions, options: []),
                  let optionsJson = String(data: optionsData, encoding: .utf8) else {
                self.clearRenderBusy(token: capturedRenderVersion)
                self.stopFollowing()
                os_log("🔴 Failed to encode options to JSON", log: self.logger, type: .error)
                self.showFailure(.renderer, forGeneration: feedbackGeneration)
                self.errorRegistry.discardStagedDocument(generation: feedbackGeneration)
                settleCompletionOnce(.failed)
                return
            }
            let callJs = !requiresSelfTestFixtureVerification
                ? "const result = await window.renderMarkdown(\(safeContentArg), \(optionsJson)); const status = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null; return { result, status };"
                : "await window.renderMarkdown(\(safeContentArg), \(optionsJson)); const status = typeof window.lastRenderStatus === 'function' ? window.lastRenderStatus() : null; const verified = window.verifyQuickLookProbe(probeHeading, probeBoldText); return { verified, status };"

            // When a usable DOM is already displayed, STAGE replacement local image
            // authorizations until DOM commit for BOTH reloads and Follow appends so a paused,
            // failed, or superseded render never revokes images still owned by the retained preview (Q22-24, Q25-02).
            let stageImagesUntilCommit = self.hasCommittedUsableRenderForCurrentDocument && (isSameDocumentReload || effectiveAppended != nil)
            var stagedImageGen: Int? = nil
            var stagedUnreadableCause: UnreadableImageCause? = nil
            if let url = capturedURL {
                let fallbackBaseDir = resolvedCanonicalBaseDirectory
                    ?? resolvedCanonicalPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().standardizedFileURL }
                    ?? url.deletingLastPathComponent().standardizedFileURL
                if stageImagesUntilCommit {
                    if let analysis = imageAnalysis {
                        stagedImageGen = self.localSchemeHandler?.stageAuthorizedResources(
                            analysis.authorizedResources,
                            baseDirectory: analysis.canonicalBaseDirectory,
                            prefixAliases: analysis.prefixAliases,
                            renderVersion: capturedRenderVersion
                        )
                        stagedUnreadableCause = analysis.unreadableImageCause
                    } else {
                        stagedImageGen = self.localSchemeHandler?.stageAuthorizedResources(
                            [],
                            baseDirectory: fallbackBaseDir,
                            renderVersion: capturedRenderVersion
                        )
                        stagedUnreadableCause = nil
                    }
                } else {
                    if let analysis = imageAnalysis {
                        self.activeImageResourceGeneration = self.localSchemeHandler?.setAuthorizedResources(
                            analysis.authorizedResources,
                            baseDirectory: analysis.canonicalBaseDirectory,
                            prefixAliases: analysis.prefixAliases,
                            renderVersion: capturedRenderVersion
                        ) ?? 0
                        self.unreadableImageCause = analysis.unreadableImageCause
                    } else {
                        self.activeImageResourceGeneration = self.localSchemeHandler?.setAuthorizedResources(
                            [],
                            baseDirectory: fallbackBaseDir,
                            renderVersion: capturedRenderVersion
                        ) ?? 0
                        self.unreadableImageCause = nil
                    }
                    self.dismissedImageFailureGeneration = nil
                }
            }
            // Derive diagnostic overrides strictly from the exact preference snapshot encoded into
            // this render submission (plus resolved final appearance) so later external preference
            // edits cannot misdescribe what this render actually used (Q7-17).
            let frozenMode = self.effectiveAppearanceMode.rawValue
            let frozenOverrides: [String: Any] = [
                "preferredAppearanceMode": frozenMode,
                "baseFontSize": capturedBaseFontSize,
                "finderPaneFontSize": capturedFinderFontSize,
                "enableMermaid": capturedPreferences.enableMermaid,
                "enableKatex": capturedPreferences.enableKatex,
                "enableTypst": capturedPreferences.enableTypst,
                "enableEmoji": capturedPreferences.enableEmoji,
                "showLineNumbers": capturedPreferences.showLineNumbers,
                "showCopyButtons": capturedPreferences.showCopyButtons,
                "collapseBlockquotesByDefault": capturedPreferences.collapseBlockquotesByDefault,
                "codeHighlightTheme": capturedPreferences.codeHighlightTheme,
                "contentsSide": capturedPreferences.contentsSide,
                "uiLanguage": capturedPreferences.uiLanguage,
                "defaultCopyFormat": capturedPreferences.defaultCopyFormat,
            ]
            let isSameScopeAppend = effectiveAppended != nil && self.hasCommittedUsableRenderForCurrentDocument && feedbackGeneration == self.errorRegistry.scope.uuidString
            self.stagedCommittedSnapshot = StagedCommittedSnapshot(
                generation: feedbackGeneration,
                renderVersion: capturedRenderVersion,
                isSameScopeAppend: isSameScopeAppend,
                content: rawContent,
                windowStartByte: capturedWindowStart,
                windowOmitsLeadingContent: capturedWindowOmitsLeadingContent,
                windowEndByte: capturedWindowEnd,
                windowStartLine: capturedWindowLine,
                windowStartLineUnknown: capturedWindowLineUnknown,
                fileSize: capturedFileSize,
                readLimit: capturedReadLimit,
                isTruncated: capturedTruncated,
                hasIncompleteTrailingSequence: capturedHasIncompleteTrailing,
                showCopyButtons: capturedPreferences.showCopyButtons,
                renderingPreferences: capturedPreferences,
                renderingPreferenceRevision: capturedPrefRevision,
                imageResourceGeneration: stagedImageGen,
                retiresImageResources: false,
                isAutomaticFollowTail: isAutomaticFollowTail,
                followSession: followSession,
                unreadableImageCause: stagedUnreadableCause,
                revision: capturedPreviewRevision,
                tailSnapshot: capturedTailSnapshot,
                canonicalPath: resolvedCanonicalPath,
                canonicalBaseDirectory: imageAnalysis?.canonicalBaseDirectory ?? resolvedCanonicalBaseDirectory
            )
            let capturedWindowMetadata = self.currentFeedbackWindowMetadata(
                url: capturedURL,
                windowOmitsLeadingContent: capturedWindowOmitsLeadingContent,
                windowEndByte: capturedWindowEnd,
                observedFileSize: capturedFileSize,
                isTruncated: capturedTruncated,
                hasIncompleteTrailingSequence: capturedHasIncompleteTrailing,
                startLineUnknown: capturedWindowLineUnknown
            )
            if isSameScopeAppend {
                // Stage append feedback context off the live slot until DOM commit so a paused or
                // fallback append never injects unseen tail lines into incidents on the retained page (Q25-02).
                self.errorRegistry.stageSameScopeContext(
                    forGeneration: feedbackGeneration,
                    renderVersion: capturedRenderVersion,
                    sourceContext: { (rawContent, capturedURL) },
                    sourceLineOffset: { capturedWindowLine },
                    sourceVirtualWrapperLines: isStandaloneMermaid ? { (leading: 1, trailing: 1) } : nil,
                    sourceWindowMetadata: { capturedWindowMetadata },
                    captureSettingsOverrides: { frozenOverrides }
                )
            } else {
                self.errorRegistry.setStagedContext(
                    forGeneration: feedbackGeneration,
                    sourceContext: { (rawContent, capturedURL) },
                    sourceLineOffset: { capturedWindowLine },
                    sourceVirtualWrapperLines: isStandaloneMermaid ? { (leading: 1, trailing: 1) } : nil,
                    sourceWindowMetadata: { capturedWindowMetadata },
                    captureSettingsOverrides: { frozenOverrides }
                )
            }
            // Use validated in-memory preferences here so main-actor render transitions never stall
            // on filesystem `stat`/reads before arming the render deadline (Q24-06).
            ErrorFeedback.capture(.renderer, phase: .started, scope: self.errorRegistry.scopeUUID(forGeneration: feedbackGeneration), settingsOverrides: frozenOverrides, useCachedPreferences: true)
            // Preserve active selection-copy controls & generation on same-document reloads until DOM commit (S5-02, S2-05).
            if !isSameDocumentReload {
                self.activeCopyGeneration = feedbackGeneration
            }
            // Q35-01 & QS-04: Apply desired Follow state on new pages AFTER announcing generation,
            // but NEVER emit `setQuickLookFollow(true)` on same-document reloads OR same-session
            // Follow appends (`isSameScopeAppend`), so a reader's wheel-scroll pause & anchor
            // during async image preparation are preserved intact.
            let preservesExistingFollowSession = isSameDocumentReload || isSameScopeAppend
            let syncFollowScript: String
            if !preservesExistingFollowSession {
                let desiredFollow = self.followEligible
                    && self.followState.enabled
                    && (followSession == nil || self.followState.session == followSession)
                syncFollowScript = " window.setQuickLookFollow && window.setQuickLookFollow(\(desiredFollow ? "true" : "false"));"
            } else {
                syncFollowScript = ""
            }
            let generationScript = "window.setFeedbackGeneration && window.setFeedbackGeneration('\(feedbackGeneration)', { sameDocument: \(preservesExistingFollowSession ? "true" : "false") });\(syncFollowScript)"
            if let runner = self.evalScriptRunnerForTesting {
                runner(generationScript) { _, _ in }
            } else {
                currentWebView.evaluateJavaScript(generationScript, completionHandler: nil)
            }
            self.logDiagnosticStage(.renderStarted)

            // Per-render owner binds deadline, selection probe, and completion together with
            // zero recursive closure cycles so superseded renders can never disarm active deadlines (Q7-01..Q7-05).
            let renderOwner = RenderSubmissionOwner(
                renderVersion: capturedRenderVersion,
                documentGeneration: capturedDocGen,
                url: capturedURL,
                stagedFeedbackGeneration: feedbackGeneration,
                submittedContent: rawContent,
                submittedWindowStartByte: capturedWindowStart,
                isAutomaticFollowTail: isAutomaticFollowTail,
                followSession: followSession,
                completion: settleCompletionOnce
            )
            self.cancelRenderTimeout()
            self.activeRenderOwner = renderOwner

            let handleAsyncResult: (Result<Any, Error>) -> Void = { [weak self, weak currentWebView] result in
                guard let self else {
                    renderOwner.settle(.cancelled)
                    return
                }
                // Verify ownership BEFORE cancelling any deadline or clearing busy token (Q7-01).
                guard self.activeRenderOwner === renderOwner, !renderOwner.isSettled else {
                    renderOwner.settle(.cancelled)
                    return
                }
                // R45 F-01: Once cancellation has been requested for this submission, ignore
                // ordinary async promise completion (whose wrapper reads global `lastRenderStatus()`,
                // which JS resets to `completed` for the restored prior page A) and let the
                // matching `handleCancelReply` or `domCommitted` acknowledgement resolve outcome.
                if renderOwner.awaitingCancellationReply {
                    return
                }
                self.activeRenderOwner = nil
                self.clearRenderBusy(token: capturedRenderVersion)
                guard let currentWebView, self.webView === currentWebView,
                      self.documentGeneration == capturedDocGen,
                      self.renderVersion.isCurrent(capturedRenderVersion),
                      self.currentURL == capturedURL else {
                    self.discardStagedCandidate(generation: feedbackGeneration, renderVersion: capturedRenderVersion)
                    renderOwner.settle(.cancelled)
                    return
                }
                switch result {
                case .failure(let error):
                    let nsError = error as NSError
                    self.stopFollowing()
                    self.usageReady = false
                    self.isSearchReady = false
                    os_log("🔴 JS Execution Error (renderMarkdown domain=%{public}@ code=%ld)", log: self.logger, type: .error, nsError.domain, nsError.code)
                    // Capture failure against THIS attempt's staged scope & frozen settings BEFORE discarding staging (Q8-05, Q22-24).
                    self.showFailure(.renderer, error: error, forGeneration: feedbackGeneration, settingsOverrides: frozenOverrides)
                    self.discardStagedCandidate(generation: feedbackGeneration, renderVersion: capturedRenderVersion)
                    renderOwner.settle(.failed)
                case .success(let value):
                    let envelope = value as? [String: Any]
                    let innerResult = envelope?["result"] as? [String: Any]
                    let statusObj = envelope?["status"] as? [String: Any]
                    let statusName = (statusObj?["status"] as? String) ?? (envelope?["status"] as? String)

                    if innerResult?["followInactive"] as? Bool == true
                        || (value as? [String: Any])?["followInactive"] as? Bool == true
                        || ((isAutomaticFollowTail || followSession != nil) && (!self.followState.enabled || self.followState.session != followSession)) {
                        // Q27-03, Q28-03: Follow was stopped or switched sessions before this Follow
                        // tail update (forced or automatic) committed: discard staging, restore the
                        // retained committed page, and settle cleanly as cancelled.
                        self.discardStagedCandidate(generation: feedbackGeneration, renderVersion: capturedRenderVersion)
                        self.restoreCommittedDisplayStateAfterCancelledUpdate()
                        renderOwner.settle(.cancelled)
                        self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                        return
                    }

                    if innerResult?["pausedWhileWaiting"] as? Bool == true || (value as? [String: Any])?["pausedWhileWaiting"] as? Bool == true {
                        // The user paused Follow before the renderer committed the automatic tail
                        // update: discard staging, restore displayed revision/offsets and usage readiness,
                        // and keep the waiting cue (Q24-03, Q25-02, Q25-08, Q25-09, Q28-09).
                        self.discardStagedCandidate(generation: feedbackGeneration, renderVersion: capturedRenderVersion)
                        if self.lastCommittedRenderingDocGen == capturedDocGen,
                           let committedPrefs = self.lastCommittedRenderingPreferences {
                            self.lastSubmittedRenderingPreferences = committedPrefs
                            self.lastSubmittedRenderingPreferenceRevision = self.lastCommittedRenderingPreferenceRevision
                        }
                        if isAutomaticFollowTail, self.followState.enabled, self.followState.session == followSession {
                            self.followState.paused = true
                            self.restorePausedFollowPreviewState(
                                revision: previousRevisionForPauseRestore,
                                tailSnapshot: previousTailSnapshotForPauseRestore,
                                pendingContent: previousPendingContentForPauseRestore,
                                markWaitingInSession: followSession
                            )
                        } else {
                            self.restoreRetainedPageUsageReadinessIfEligible()
                        }
                        renderOwner.settle(.cancelled)
                        self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                        return
                    }
                    if innerResult?["needsFullRender"] as? Bool == true || (value as? [String: Any])?["needsFullRender"] as? Bool == true {
                        // Permit AT MOST ONE fallback from an incremental append request; reject
                        // repeated `needsFullRender` or a full-render refusal as an actionable failure (Q22-17).
                        if effectiveAppended != nil && !isFallbackFromAppend {
                            let handoff = renderOwner.takeCompletionForHandoff()
                            self.discardStagedCandidate(generation: feedbackGeneration, renderVersion: capturedRenderVersion)
                            self.renderPendingMarkdown(
                                isFallbackFromAppend: true,
                                isAutomaticFollowTail: isAutomaticFollowTail,
                                followSession: followSession,
                                previousRevisionForPauseRestore: previousRevisionForPauseRestore,
                                previousTailSnapshotForPauseRestore: previousTailSnapshotForPauseRestore,
                                previousPendingContentForPauseRestore: previousPendingContentForPauseRestore,
                                completion: handoff
                            )
                            return
                        }
                        self.stopFollowing()
                        self.usageReady = false
                        self.isSearchReady = false
                        os_log("🔴 renderMarkdown repeatedly requested full render", log: self.logger, type: .error)
                        self.showFailure(.renderer, forGeneration: feedbackGeneration, settingsOverrides: frozenOverrides)
                        self.discardStagedCandidate(generation: feedbackGeneration, renderVersion: capturedRenderVersion)
                        renderOwner.settle(.failed)
                        self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                        return
                    }
                    if statusName == "superseded" {
                        // Retire uncommitted stage, snapshot, and staged images on superseded Preview
                        // so a late `domCommitted` can never overwrite the retained document's scope (Q22-21, Q22-24).
                        self.discardStagedCandidate(generation: feedbackGeneration, renderVersion: capturedRenderVersion)
                        renderOwner.settle(.cancelled)
                        self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                        return
                    }
                    if statusName == "failed" || statusName == "invalidated" {
                        self.stopFollowing()
                        self.usageReady = false
                        self.isSearchReady = false
                        os_log("🔴 renderMarkdown reported failed status", log: self.logger, type: .error)
                        self.showFailure(.renderer, forGeneration: feedbackGeneration, settingsOverrides: frozenOverrides)
                        self.discardStagedCandidate(generation: feedbackGeneration, renderVersion: capturedRenderVersion)
                        renderOwner.settle(.failed)
                        self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                        return
                    }
                    let probeVerified = (envelope?["verified"] as? Bool) ?? (value as? Bool)
                    // Require an explicit positive terminal `completed` status (or matching `domCommitted`
                    // acknowledgement for this generation); reject nil, empty, or unknown statuses as unverified (Q22-16).
                    let positiveTerminalStatus = (statusName == "completed")
                        || (requiresSelfTestFixtureVerification && probeVerified == true)
                        || (self.errorRegistry.scope.uuidString == feedbackGeneration && !self.errorRegistry.hasStagedScope && self.stagedCommittedSnapshot == nil && self.hasCommittedUsableRenderForCurrentDocument)
                    guard positiveTerminalStatus else {
                        self.stopFollowing()
                        self.usageReady = false
                        self.isSearchReady = false
                        os_log("🔴 renderMarkdown returned unverified status", log: self.logger, type: .error)
                        self.showFailure(.renderer, forGeneration: feedbackGeneration, settingsOverrides: frozenOverrides)
                        self.discardStagedCandidate(generation: feedbackGeneration, renderVersion: capturedRenderVersion)
                        renderOwner.settle(.failed)
                        return
                    }
                    // Separate probe fixture evidence from presentation: if an edited fixture rendered
                    // cleanly (`completed`) yet did not match the self-test probe text, log `renderUnverified`
                    // and withhold the `rendered` probe marker while STILL showing the usable preview (Q22-54).
                    let probeMatched = !requiresSelfTestFixtureVerification || probeVerified == true
                    if requiresSelfTestFixtureVerification && !probeMatched {
                        self.logDiagnosticStage(.renderUnverified)
                        os_log("Quick Look probe did not verify the rendered fixture; showing normal preview without rendered marker", log: self.logger, type: .default)
                    }
                    currentWebView.isHidden = false
                    self.hasCommittedUsableRenderForCurrentDocument = true
                    self.commitDOMGeneration(feedbackGeneration, renderVersion: capturedRenderVersion)
                    // R62 Q-F04: Adopt the renderer's effective zoom (including snapshot zoom
                    // submitted inline in render options) so the first pinch never shrinks back
                    // to the global default zoom.
                    let effectivePreviewZoom = (statusObj?["readingZoom"] as? NSNumber)?.doubleValue
                        ?? (envelope?["readingZoom"] as? NSNumber)?.doubleValue
                        ?? submittedSnapshotZoom
                    if let effectivePreviewZoom, effectivePreviewZoom.isFinite, effectivePreviewZoom > 0 {
                        currentWebView.adoptRenderSnapshotZoom(
                            CGFloat(effectivePreviewZoom),
                            capturedUserZoomRevision: capturedZoomRevForSnapshot
                        )
                    }
                    if self.pendingDeferredReadingRestoreDocGen == capturedDocGen
                        || self.appliedReadingSnapshotDocGen != capturedDocGen {
                        self.applyDeferredReadingSnapshotIfEligible()
                    }
                    if self.errorRegistry.scope.uuidString == feedbackGeneration {
                        self.lastCommittedPreviewContent = rawContent
                        self.lastCommittedWindowStartByte = capturedWindowStart
                        self.lastCommittedWindowOmitsLeadingContent = capturedWindowOmitsLeadingContent
                        self.committedShowCopyButtons = capturedPreferences.showCopyButtons
                        self.lastCommittedRenderingPreferences = capturedPreferences
                        self.lastCommittedRenderingDocGen = capturedDocGen
                        self.lastCommittedRenderingPreferenceRevision = max(
                            self.lastCommittedRenderingPreferenceRevision,
                            capturedPrefRevision
                        )
                        if let supPrefRev = self.suppressedDeferredPreferenceRevision,
                           capturedPrefRevision >= supPrefRev {
                            self.suppressedDeferredPreferenceRevision = nil
                            self.dismissedDeferredPreferenceRevision = nil
                        }
                        if let resolvedCanonicalPath {
                            self.committedDocumentCanonicalPath = resolvedCanonicalPath
                            self.currentDocumentCanonicalPath = resolvedCanonicalPath
                            if self.pendingRenderCanonicalPath == resolvedCanonicalPath {
                                self.pendingRenderCanonicalPath = nil
                            }
                        }
                        if let committedBase = imageAnalysis?.canonicalBaseDirectory ?? resolvedCanonicalBaseDirectory {
                            self.committedDocumentCanonicalBaseDirectory = committedBase
                            self.currentDocumentCanonicalBaseDirectory = committedBase
                            if self.pendingRenderCanonicalBaseDirectory == committedBase {
                                self.pendingRenderCanonicalBaseDirectory = nil
                            }
                        }
                    }
                    if self.stagedCommittedSnapshot?.generation == feedbackGeneration {
                        self.stagedCommittedSnapshot = nil
                    }
                    self.removeResolvedRenderNotices()
                    if resourceAnalysisTimedOut {
                        // Q33-08 & Q34-10: Track unfinished image analysis separately from confirmed
                        // image load failures. Only claim unreadable local images when local image
                        // references were confirmed; for inconclusive >512 KiB documents (which may
                        // reference only HTTPS images), report incomplete analysis with Reload instead.
                        self.incompleteImageAnalysisGeneration = self.activeImageResourceGeneration
                        let effectiveImageClassification = classificationBox.get()
                        if effectiveImageClassification == .confirmedLocal {
                            self.previewHasUnreadableImages = true
                            self.unreadableImageCause = nil
                            self.updateTruncationNotice(self.displayedPreviewIsTruncated, presentIncident: false)
                            if self.showsImageWarning {
                                let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                                self.showFailure(.images, phase: .timeout, error: timeoutErr, stage: "image-analysis-timeout", forGeneration: feedbackGeneration, settingsOverrides: frozenOverrides)
                            }
                        } else if effectiveImageClassification == .inconclusive {
                            self.previewHasUnreadableImages = false
                            self.unreadableImageCause = nil
                            self.updateTruncationNotice(self.displayedPreviewIsTruncated, presentIncident: false)
                            if !self.followState.enabled {
                                let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                                let incident = self.errorRegistry.nativeFailure(
                                    .images,
                                    phase: .timeout,
                                    error: timeoutErr,
                                    stage: "image-analysis-timeout",
                                    forGeneration: feedbackGeneration,
                                    settingsOverrides: frozenOverrides
                                )
                                IncidentNotice.attach(
                                    to: self.view,
                                    incident: incident,
                                    guidance: "Image analysis did not finish in time. Reload to check images again.",
                                    recoveryTitle: "Reload",
                                    recovery: { [weak self] in self?.reloadFileManually() },
                                    dismissesOnRecovery: true,
                                    preserveOtherKinds: true,
                                    noticeGroupKey: "image-analysis-timeout"
                                )
                            }
                        } else {
                            self.updateTruncationNotice(self.displayedPreviewIsTruncated, presentIncident: false)
                        }
                    } else {
                        if self.incompleteImageAnalysisGeneration == self.activeImageResourceGeneration {
                            self.incompleteImageAnalysisGeneration = nil
                        }
                        if !self.previewHasUnreadableImages {
                            // Clean render commit: retire stale image notices if no new read failures occurred,
                            // and rebind any still-mounted limit recovery notice to the committed render (S2-08, Q22-23).
                            self.removeImageNotices()
                            self.updateTruncationNotice(self.displayedPreviewIsTruncated, presentIncident: false)
                        }
                    }
                    self.refreshLimitRecovery()
                    // The renderer cleared its waiting notice for the newly displayed content.
                    self.followState.previewDidRender()
                    self.usageReady = true
                    self.usage.rendered()
                    os_log("🔵 renderMarkdown completed successfully", log: self.logger, type: .debug)
                    if let token = probeToken, probeMatched {
                        self.logDiagnosticStage(.rendered)
                        let bundle = Bundle(for: type(of: self))
                        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
                        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
                        os_log("%{public}@", log: self.logger, type: .default,
                               QuickLookProbeEvidence.marker(token: token, version: version, build: build, stage: "rendered", nonce: probeNonce))
                    }
                    self.isSearchReady = true
                    renderOwner.settle(probeMatched ? .succeeded : .failed)
                    self.completePendingSearchRequest()
                    self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                }
                
                self.resolveInitialReadingPositionAfterCommit(
                    forDocGen: capturedDocGen,
                    renderVersion: capturedRenderVersion,
                    url: capturedURL,
                    canonicalPath: resolvedCanonicalPath,
                    webView: currentWebView,
                    feedbackGeneration: feedbackGeneration
                )
            }
            // Arm bounded post-handshake render deadline on `renderOwner` via a controller method
            // so neither `RenderSubmissionOwner` nor the probe closure holds a strong reference
            // cycle to `self`, `currentWebView`, or `owner` (Q7-01..Q7-04).
            let renderDeadlineSeconds = self.renderTimeoutIntervalForTesting ?? self.renderTimeoutInterval
            let probeTimeoutSeconds = self.selectionProbeTimeoutForTesting ?? min(3.0, max(0.05, renderDeadlineSeconds))
            self.scheduleRenderDeadline(
                owner: renderOwner,
                currentWebView: currentWebView,
                capturedDocGen: capturedDocGen,
                capturedRenderVersion: capturedRenderVersion,
                capturedURL: capturedURL,
                feedbackGeneration: feedbackGeneration,
                renderDeadlineSeconds: renderDeadlineSeconds,
                probeTimeoutSeconds: probeTimeoutSeconds,
                settingsOverrides: frozenOverrides
            )
            if let runner = self.asyncScriptRunnerForTesting {
                runner(callJs, handleAsyncResult)
            } else {
                currentWebView.callAsyncJavaScript(
                    callJs,
                    arguments: ["probeHeading": QuickLookProbeEvidence.heading, "probeBoldText": QuickLookProbeEvidence.boldText],
                    in: nil,
                    in: WKContentWorld.page,
                    completionHandler: handleAsyncResult
                )
            }
        }

        let analysisPathKey = capturedCanonicalPath ?? capturedURL?.standardizedFileURL.path ?? "doc-\(capturedDocGen)"
        let customImageAnalysisRunner = self.imageAnalysisRunnerForTesting
        let buildFallbackOptions: () -> [String: Any] = {
            let contextValue = capturedPreviewMode == .compact ? "finder" : "quicklook"
            var fallbackOptions: [String: Any] = ["context": contextValue, "renderVersion": capturedRenderVersion]
            WebRendererHost.applyRenderingPreferences(to: &fallbackOptions, preferences: capturedPreferences)
            fallbackOptions["documentId"] = capturedCanonicalPath.map { ReadingJourneyStore.documentID(canonicalPath: $0) } ?? "quicklook-doc-\(capturedDocGen)"
            fallbackOptions["followFile"] = capturedFollowCapability
            fallbackOptions["canOpenInHostApp"] = capturedCanOpenInHostApp
            if effectiveAppended != nil { fallbackOptions["followAppendBase"] = baseLength }
            if capturedWindowOmitsLeadingContent {
                if capturedWindowLineUnknown {
                    fallbackOptions["sourceLineStartUnknown"] = true
                } else {
                    fallbackOptions["sourceLineStart"] = capturedWindowLine
                }
                fallbackOptions["windowStartsAfterByteZero"] = true
            }
            fallbackOptions["selectionCopy"] = SelectionCopyBridge.enabled(expanded: capturedPreviewMode != .compact, visible: true, fileExtension: capturedURL?.pathExtension)
            if capturedURL?.pathExtension.lowercased() == "tsv" {
                fallbackOptions["format"] = "tsv"
                fallbackOptions["isTruncated"] = capturedTruncated
            }
            if let url = capturedURL {
                if let capturedReadingOptions {
                    fallbackOptions.merge(capturedReadingOptions) { _, new in new }
                }
                fallbackOptions["filename"] = url.lastPathComponent
                let fallbackBase = capturedCanonicalBaseDirectory
                    ?? capturedCanonicalPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().standardizedFileURL }
                    ?? url.deletingLastPathComponent().standardizedFileURL
                fallbackOptions["baseUrl"] = fallbackBase.path
            }
            if effectiveAppended == nil, let prev = capturedPrevMarkdown, !prev.isEmpty {
                fallbackOptions["prevContent"] = prev
            }
            return fallbackOptions
        }

        // Q31-04, Q33-08, Q34-09 & R46 F-07: Classify image markup off-main under the analysis
        // deadline BEFORE reserving physical image-analysis slots so remote-only documents never
        // wait on blocked physical slots AND deeply nested image descriptions never stall the UI thread.
        let needsFilesystemCanonicalLookup = (capturedURL != nil && capturedCanonicalPath == nil)
        let isTSVForScan = capturedURL?.pathExtension.lowercased() == "tsv"
        let slotTracker = ImageAnalysisSlotTracker()
        self.activeImageAnalysisSlotTracker = slotTracker
        let analysisStartUptime = ProcessInfo.processInfo.systemUptime

        let makeAnalysisDeadlineWork: (UUID?) -> DispatchWorkItem = { waiterID in
            DispatchWorkItem { [weak self] in
                guard let self,
                      self.documentGeneration == capturedDocGen,
                      self.webViewEpoch == capturedWebViewEpoch,
                      self.renderVersion.isCurrent(capturedRenderVersion),
                      self.currentURL == capturedURL else { return }
                self.imageAnalysisTimeoutWorkItem = nil
                self.imageAnalysisOutcomeSettlement = nil
                let (trackedWaiter, runningToken) = slotTracker.timeOutAndTakeState()
                if self.activeImageAnalysisSlotTracker === slotTracker {
                    self.activeImageAnalysisSlotTracker = nil
                }
                if let waiterID {
                    if self.activeImageAnalysisWaiterID == waiterID {
                        self.activeImageAnalysisWaiterID = nil
                    }
                    PhysicalImageAnalysisLimiter.shared.cancelWaiter(waiterID)
                }
                if let trackedWaiter, trackedWaiter != waiterID {
                    if self.activeImageAnalysisWaiterID == trackedWaiter {
                        self.activeImageAnalysisWaiterID = nil
                    }
                    PhysicalImageAnalysisLimiter.shared.cancelWaiter(trackedWaiter)
                }
                if let runningToken {
                    PhysicalImageAnalysisLimiter.shared.markTimedOut(runningToken)
                }
                analysisCancelToken.cancel()
                if self.activeImageAnalysisCancelToken === analysisCancelToken {
                    self.activeImageAnalysisCancelToken = nil
                }
                os_log("🟡 Image analysis timed out (%{public}.1fs); proceeding with text-only render and image notice.", log: self.logger, type: .default, analysisTimeout)
                submitPreparedRenderOnMain(buildFallbackOptions(), nil, capturedCanonicalPath, capturedCanonicalBaseDirectory, true)
            }
        }

        let startDetachedAnalysis: @Sendable (UUID?) -> Void = { slotToken in
            if analysisCancelToken.isCancelled || !renderVersionCounter.isCurrent(capturedRenderVersion) {
                if let slotToken {
                    PhysicalImageAnalysisLimiter.shared.release(slotToken)
                }
                return
            }
            Self.imageAnalysisQueue.async { [weak self] in
                defer {
                    if let slotToken {
                        PhysicalImageAnalysisLimiter.shared.release(slotToken)
                    }
                }
                // Capture ONLY immutable inputs across the potentially blocking image scan so a
                // stalled volume never retains `PreviewViewController` after timeout or dismissal (Q14-05).
                let isObsolete: () -> Bool = {
                    return analysisCancelToken.isCancelled || !renderVersionCounter.isCurrent(capturedRenderVersion)
                }

                let resolvedCanonicalPath: String?
                if let capturedCanonicalPath {
                    resolvedCanonicalPath = capturedCanonicalPath
                } else if let url = capturedURL {
                    resolvedCanonicalPath = metadataLookup?(url).canonicalPath ?? ReadingJourneyStore.path(url)
                } else {
                    resolvedCanonicalPath = nil
                }
                // R43 F-05: Carry the read-bound canonical directory into image analysis so a
                // retargeted parent symlink after a successful read never pairs directory A's text
                // with directory B's images or base URL.
                let resolvedCanonicalBaseDirectory: URL?
                if let capturedCanonicalBaseDirectory {
                    resolvedCanonicalBaseDirectory = capturedCanonicalBaseDirectory
                } else if capturedOriginallySymlink != true, let resolvedCanonicalPath {
                    resolvedCanonicalBaseDirectory = URL(fileURLWithPath: resolvedCanonicalPath)
                        .deletingLastPathComponent()
                        .standardizedFileURL
                } else {
                    resolvedCanonicalBaseDirectory = nil
                }
                let effectiveReadingOptions: [String: Any]?
                if let capturedReadingOptions {
                    effectiveReadingOptions = capturedReadingOptions
                } else if !suppressTailReadingSave, let resolvedCanonicalPath {
                    effectiveReadingOptions = ReadingJourneyBridge.options(canonicalPath: resolvedCanonicalPath)
                } else {
                    effectiveReadingOptions = nil
                }

                let contextValue = capturedPreviewMode == .compact ? "finder" : "quicklook"
                var options: [String: Any] = ["context": contextValue, "renderVersion": capturedRenderVersion]
                WebRendererHost.applyRenderingPreferences(to: &options, preferences: capturedPreferences)
                // Keep stable preview document identity separate from rotating feedback generation so
                // same-file reloads preserve Quick Look text selection protection (S2-09).
                options["documentId"] = resolvedCanonicalPath.map { ReadingJourneyStore.documentID(canonicalPath: $0) } ?? "quicklook-doc-\(capturedDocGen)"
                options["followFile"] = capturedFollowCapability
                options["canOpenInHostApp"] = capturedCanOpenInHostApp
                if effectiveAppended != nil { options["followAppendBase"] = baseLength }
                if capturedWindowOmitsLeadingContent {
                    if capturedWindowLineUnknown {
                        // Bounded tail lookback does not know the absolute starting line (Q9-09).
                        options["sourceLineStartUnknown"] = true
                    } else {
                        options["sourceLineStart"] = capturedWindowLine
                    }
                    // Explicitly indicate omitted leading text (excluding BOM-only offsets) even when bounded prefix scan left startLine == 0 (Q8-04, R44 F-10).
                    options["windowStartsAfterByteZero"] = true
                }
                options["selectionCopy"] = SelectionCopyBridge.enabled(expanded: capturedPreviewMode != .compact, visible: true, fileExtension: capturedURL?.pathExtension)
                if capturedURL?.pathExtension.lowercased() == "tsv" {
                    options["format"] = "tsv"
                    options["isTruncated"] = capturedTruncated
                }
                let imageAnalysis: MarkdownImageDataCollector.AnalysisResult?
                if let url = capturedURL {
                    if let readingOptions = effectiveReadingOptions {
                        options.merge(readingOptions) { _, new in new }
                    }
                    options["filename"] = url.lastPathComponent
                    let isTSV = url.pathExtension.lowercased() == "tsv"
                    if !isTSV && (classificationBox.get() != .none || customImageAnalysisRunner != nil) {
                        let analysis: MarkdownImageDataCollector.AnalysisResult
                        if let customImageAnalysisRunner {
                            analysis = customImageAnalysisRunner(url, content, isObsolete)
                        } else {
                            analysis = MarkdownImageDataCollector.analyze(
                                from: url,
                                content: content,
                                limits: .default,
                                includeInlinePayload: true,
                                readableRoots: MarkdownImageDataCollector.quickLookReadableRoots,
                                stripLeadingFrontMatter: !capturedWindowOmitsLeadingContent && !capturedWindowLineUnknown,
                                canonicalBaseDirectoryOverride: resolvedCanonicalBaseDirectory,
                                shouldCancel: isObsolete
                            )
                        }
                        imageAnalysis = analysis
                        // Derive image baseUrl from the collector's canonical directory so parent-relative
                        // paths (`../img.png`) through symlinked directories match authorized scheme keys (Q15-07).
                        options["baseUrl"] = analysis.canonicalBaseDirectory.path
                        if !analysis.inlinePayload.isEmpty {
                            options["imageAssets"] = analysis.inlinePayload.assets
                            options["imageAliases"] = analysis.inlinePayload.aliases
                        }
                    } else {
                        // Q34-09 & R43 F-05: For known empty-image Markdown documents and TSVs,
                        // derive baseUrl from the read-bound canonical directory without invoking the collector.
                        if let resolvedCanonicalBaseDirectory {
                            options["baseUrl"] = resolvedCanonicalBaseDirectory.path
                        } else if let resolvedCanonicalPath {
                            options["baseUrl"] = URL(fileURLWithPath: resolvedCanonicalPath).deletingLastPathComponent().path
                        } else {
                            options["baseUrl"] = url.deletingLastPathComponent().path
                        }
                        imageAnalysis = nil
                    }
                } else {
                    imageAnalysis = nil
                }
                beforeAnalysisComplete?()
                if isObsolete() {
                    DispatchQueue.main.async { [weak self] in
                        if !didSubmitToWebView {
                            self?.clearRenderBusy(token: capturedRenderVersion)
                            settleCompletionOnce(.cancelled)
                        }
                    }
                    return
                }
                if effectiveAppended == nil, let prev = capturedPrevMarkdown, !prev.isEmpty {
                    options["prevContent"] = prev
                }

                let preparedOptions = options
                DispatchQueue.main.async {
                    submitPreparedRenderOnMain(preparedOptions, imageAnalysis, resolvedCanonicalPath, resolvedCanonicalBaseDirectory, false)
                }
            }
        }

        // R46 F-07: Acquire physical image slots directly off-main right after classification so
        // no unnecessary main-actor hop delays starting image analysis or blocks main-thread waiters.
        let beginPhysicalScanOrDirectAnalysisOffMain: @Sendable () -> Void = { [weak self] in
            if self == nil || analysisCancelToken.isCancelled || !renderVersionCounter.isCurrent(capturedRenderVersion) {
                return
            }
            let remainingBudget = max(0.01, analysisTimeout - (ProcessInfo.processInfo.systemUptime - analysisStartUptime))
            let needsPhysicalImageScan = capturedURL != nil
                && !isTSVForScan
                && (classificationBox.get() != .none || customImageAnalysisRunner != nil || needsFilesystemCanonicalLookup)
            if needsPhysicalImageScan {
                let acquireResult = PhysicalImageAnalysisLimiter.shared.acquireOrWait(
                    pathKey: analysisPathKey,
                    onExhausted: { [weak self] in
                        DispatchQueue.main.async {
                            guard let self,
                                  !analysisCancelToken.isCancelled,
                                  self.documentGeneration == capturedDocGen,
                                  self.webViewEpoch == capturedWebViewEpoch,
                                  self.renderVersion.isCurrent(capturedRenderVersion),
                                  self.currentURL == capturedURL else { return }
                            self.activeImageAnalysisWaiterID = nil
                            self.imageAnalysisTimeoutWorkItem?.cancel()
                            self.imageAnalysisTimeoutWorkItem = nil
                            makeAnalysisDeadlineWork(nil).perform()
                        }
                    }
                ) { [weak self] grantedToken in
                    guard !analysisCancelToken.isCancelled,
                          renderVersionCounter.isCurrent(capturedRenderVersion),
                          slotTracker.markGranted(grantedToken) else {
                        PhysicalImageAnalysisLimiter.shared.release(grantedToken)
                        return
                    }
                    DispatchQueue.main.async {
                        guard let self,
                              !analysisCancelToken.isCancelled,
                              self.documentGeneration == capturedDocGen,
                              self.webViewEpoch == capturedWebViewEpoch,
                              self.renderVersion.isCurrent(capturedRenderVersion),
                              self.currentURL == capturedURL else { return }
                        self.activeImageAnalysisWaiterID = nil
                        self.imageAnalysisTimeoutWorkItem?.cancel()
                        let scanDeadline = makeAnalysisDeadlineWork(nil)
                        self.imageAnalysisTimeoutWorkItem = scanDeadline
                        let scanRemaining = max(0.01, analysisTimeout - (ProcessInfo.processInfo.systemUptime - analysisStartUptime))
                        DispatchQueue.main.asyncAfter(deadline: .now() + scanRemaining, execute: scanDeadline)
                    }
                    startDetachedAnalysis(grantedToken)
                }
                switch acquireResult {
                case .acquired(let token):
                    guard !analysisCancelToken.isCancelled,
                          renderVersionCounter.isCurrent(capturedRenderVersion),
                          slotTracker.markGranted(token) else {
                        PhysicalImageAnalysisLimiter.shared.release(token)
                        return
                    }
                    startDetachedAnalysis(token)
                case .exhausted:
                    // R58 Q-03: Pool (including reserve lane) is hard-exhausted; degrade immediately
                    // instead of waiting out the full analysis timeout budget.
                    DispatchQueue.main.async {
                        guard let self,
                              !analysisCancelToken.isCancelled,
                              self.documentGeneration == capturedDocGen,
                              self.webViewEpoch == capturedWebViewEpoch,
                              self.renderVersion.isCurrent(capturedRenderVersion),
                              self.currentURL == capturedURL else { return }
                        self.activeImageAnalysisWaiterID = nil
                        self.imageAnalysisTimeoutWorkItem?.cancel()
                        self.imageAnalysisTimeoutWorkItem = nil
                        makeAnalysisDeadlineWork(nil).perform()
                    }
                case .waiting(let waiterID, let hasTimedOutBlocker):
                    switch slotTracker.recordWaiting(waiterID) {
                    case .cancelled:
                        PhysicalImageAnalysisLimiter.shared.cancelWaiter(waiterID)
                        return
                    case .alreadyGranted:
                        return
                    case .registered:
                        break
                    }
                    if analysisCancelToken.isCancelled || !renderVersionCounter.isCurrent(capturedRenderVersion) {
                        let (w, tok) = slotTracker.cancelAndTakeState()
                        if let w {
                            PhysicalImageAnalysisLimiter.shared.cancelWaiter(w)
                        }
                        if let tok {
                            PhysicalImageAnalysisLimiter.shared.markTimedOut(tok)
                        }
                        return
                    }
                    let waitDeadline = hasTimedOutBlocker ? min(remainingBudget, 0.25) : remainingBudget
                    DispatchQueue.main.async {
                        guard let self,
                              !analysisCancelToken.isCancelled,
                              self.documentGeneration == capturedDocGen,
                              self.webViewEpoch == capturedWebViewEpoch,
                              self.renderVersion.isCurrent(capturedRenderVersion),
                              self.currentURL == capturedURL else {
                            let (w, tok) = slotTracker.cancelAndTakeState()
                            if let w {
                                PhysicalImageAnalysisLimiter.shared.cancelWaiter(w)
                            }
                            if let tok {
                                PhysicalImageAnalysisLimiter.shared.markTimedOut(tok)
                            }
                            return
                        }
                        guard slotTracker.isWaiting(waiterID) else { return }
                        self.activeImageAnalysisWaiterID = waiterID
                        self.imageAnalysisTimeoutWorkItem?.cancel()
                        let analysisDeadlineWork = makeAnalysisDeadlineWork(waiterID)
                        self.imageAnalysisTimeoutWorkItem = analysisDeadlineWork
                        DispatchQueue.main.asyncAfter(deadline: .now() + waitDeadline, execute: analysisDeadlineWork)
                    }
                }
            } else {
                startDetachedAnalysis(nil)
            }
        }

        let initialDeadlineWork = makeAnalysisDeadlineWork(nil)
        self.imageAnalysisTimeoutWorkItem = initialDeadlineWork
        DispatchQueue.main.asyncAfter(deadline: .now() + analysisTimeout, execute: initialDeadlineWork)
        if hasImageMarkupHint && !isTSVForScan {
            Self.imageClassificationQueue.async {
                let isObsolete: () -> Bool = {
                    analysisCancelToken.isCancelled || !renderVersionCounter.isCurrent(capturedRenderVersion)
                }
                if isObsolete() { return }
                let classified = MarkdownImageDataCollector.classifyLocalImageCandidate(
                    in: content,
                    isMarkdownSource: isMarkdownForImages,
                    stripLeadingFrontMatter: stripLeadingFrontMatterForImages,
                    shouldCancel: isObsolete
                )
                guard !isObsolete() else { return }
                classificationBox.set(classified)
                beginPhysicalScanOrDirectAnalysisOffMain()
            }
        } else {
            beginPhysicalScanOrDirectAnalysisOffMain()
        }
    }

    @MainActor
    private func scheduleRenderDeadline(
        owner: RenderSubmissionOwner,
        currentWebView: WKWebView,
        capturedDocGen: Int,
        capturedRenderVersion: Int,
        capturedURL: URL?,
        feedbackGeneration: String,
        renderDeadlineSeconds: TimeInterval,
        probeTimeoutSeconds: TimeInterval,
        failureKind: FailureKind = .renderer,
        settingsOverrides: [String: Any] = [:],
        discardStagedOnTimeout: Bool = true,
        allowSelectionDeferral: Bool = true,
        selectionDeferralCycle: Int = 0
    ) {
        owner.arm(after: renderDeadlineSeconds) { [weak self, weak currentWebView, weak owner] in
            guard let self, let owner,
                  self.activeRenderOwner === owner,
                  !owner.isSettled,
                  let currentWebView, self.webView === currentWebView,
                  self.documentGeneration == capturedDocGen,
                  self.renderVersion.isCurrent(capturedRenderVersion),
                  self.currentURL == capturedURL else { return }
            let failForTimeout: @MainActor () -> Void = { [weak self, weak currentWebView, weak owner] in
                guard let self, let owner,
                      self.activeRenderOwner === owner,
                      !owner.isSettled,
                      self.documentGeneration == capturedDocGen,
                      self.renderVersion.isCurrent(capturedRenderVersion),
                      self.currentURL == capturedURL else { return }
                self.activeRenderOwner = nil
                _ = self.renderVersion.next()
                self.clearRenderBusy(token: capturedRenderVersion)
                // Mark the timed-out WebView for replacement on next explicit reload or file switch (Q12-06).
                self.rendererNeedsReload = true
                self.stopFollowing()
                self.usageReady = false
                self.isSearchReady = false
                currentWebView?.evaluateJavaScript("window.invalidateRender && window.invalidateRender();", completionHandler: nil)
                os_log("🔴 Post-handshake render timed out (%{public}.1fs)! Showing recovery and resuming polling.", log: self.logger, type: .error, renderDeadlineSeconds)
                // Capture timeout incident with explicit `.timeout` phase, ETIMEDOUT code, and
                // operation stage against this attempt's staged scope & settings BEFORE discarding staging (Q8-05, Q13-06, Q22-24, Q34-11).
                let renderTimeoutError = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                if failureKind == .source {
                    self.showFailure(.source, phase: .timeout, error: renderTimeoutError, stage: "render-source", forGeneration: feedbackGeneration, settingsOverrides: settingsOverrides)
                } else {
                    self.showFailure(.renderer, phase: .timeout, error: renderTimeoutError, stage: "render-markdown", forGeneration: feedbackGeneration, settingsOverrides: settingsOverrides)
                }
                if discardStagedOnTimeout {
                    self.discardStagedCandidate(generation: feedbackGeneration)
                }
                owner.settle(.failed)
            }
            let settleSelectionDeferredNonDestructively: @MainActor () -> Void = { [weak self, weak currentWebView, weak owner] in
                guard let self, let owner,
                      self.activeRenderOwner === owner,
                      !owner.isSettled,
                      let currentWebView, self.webView === currentWebView,
                      self.documentGeneration == capturedDocGen,
                      self.renderVersion.isCurrent(capturedRenderVersion),
                      self.currentURL == capturedURL else { return }
                // Cancel JavaScript's waiting deferred render BEFORE retiring native ownership and
                // staging so JS can never publish the cancelled candidate after selection clears.
                // If JS already committed B in the race, reconcile B cleanly as active (Q24-01).
                // R45 F-01: Mark the submission as awaiting cancellation BEFORE dispatching the
                // cancel script so an arriving render-promise callback cannot misread restored A's
                // global `completed` status as a commit for B.
                owner.awaitingCancellationReply = true
                var cancelSettled = false
                owner.armSelectionProbe(timeout: probeTimeoutSeconds) {
                    guard !cancelSettled else { return }
                    cancelSettled = true
                    failForTimeout()
                }
                let handleCancelReply: (Any?, Error?) -> Void = { [weak self, weak currentWebView, weak owner] reply, cancelError in
                    guard let self, let owner,
                          !cancelSettled,
                          self.activeRenderOwner === owner,
                          !owner.isSettled,
                          let currentWebView, self.webView === currentWebView,
                          self.documentGeneration == capturedDocGen,
                          self.renderVersion.isCurrent(capturedRenderVersion),
                          self.currentURL == capturedURL else { return }
                    cancelSettled = true
                    owner.cancelSelectionProbe()
                    if cancelError != nil {
                        failForTimeout()
                        return
                    }
                    let replyDict = reply as? [String: Any]
                    let jsCommitted = (replyDict?["committed"] as? Bool) == true
                    let nativeAlreadyCommitted = self.errorRegistry.scope.uuidString == feedbackGeneration
                        && !self.errorRegistry.hasStagedScope
                        && self.stagedCommittedSnapshot == nil
                    if jsCommitted || nativeAlreadyCommitted {
                        self.activeRenderOwner = nil
                        self.clearRenderBusy(token: capturedRenderVersion)
                        self.lastCommittedWindowStartByte = owner.submittedWindowStartByte
                        self.hasCommittedUsableRenderForCurrentDocument = true
                        self.commitDOMGeneration(feedbackGeneration)
                        currentWebView.isHidden = false
                        self.removeResolvedRenderNotices()
                        self.refreshLimitRecovery()
                        self.followState.previewDidRender()
                        self.usageReady = true
                        self.usage.rendered()
                        self.isSearchReady = true
                        owner.settle(.succeeded)
                        self.completePendingSearchRequest()
                        self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                        return
                    }
                    let deferredCandidateRevision = self.stagedCommittedSnapshot?.revision ?? self.previewRevision
                    let deferredCandidatePrefRevision = self.stagedCommittedSnapshot?.renderingPreferenceRevision ?? self.lastSubmittedRenderingPreferenceRevision
                    let deferredCandidatePrefs = self.stagedCommittedSnapshot?.renderingPreferences ?? self.lastSubmittedRenderingPreferences
                    self.activeRenderOwner = nil
                    _ = self.renderVersion.next()
                    self.clearRenderBusy(token: capturedRenderVersion)
                    if discardStagedOnTimeout {
                        self.discardStagedCandidate(generation: feedbackGeneration)
                    }
                    // Q27-02 & R44 F-03: ALWAYS restore `previewRevision`, `lastTailSnapshot`, and
                    // submitted preference baseline to the last committed state so a cancelled
                    // preference update never becomes the baseline for subsequent font-only updates,
                    // while tracking the suppressed preference revision so unchanged polls do not spin.
                    let baselineRevision = self.lastCommittedPreviewRevision
                    let wasDismissedForThisRevision = owner.dismissedWhileDeferred
                        || (deferredCandidateRevision != nil && deferredCandidateRevision == self.dismissedDeferredRevision)
                    if let deferredCandidateRevision, deferredCandidateRevision != baselineRevision {
                        if wasDismissedForThisRevision {
                            self.dismissedDeferredRevision = deferredCandidateRevision
                            self.suppressedDeferredRevision = nil
                            self.suppressedDeferredBaselineRevision = nil
                        } else {
                            self.suppressedDeferredRevision = deferredCandidateRevision
                            self.suppressedDeferredBaselineRevision = baselineRevision
                            self.dismissedDeferredRevision = nil
                        }
                    }
                    if self.lastCommittedRenderingDocGen == capturedDocGen,
                       let committedPrefs = self.lastCommittedRenderingPreferences {
                        self.lastSubmittedRenderingPreferences = committedPrefs
                        self.lastSubmittedRenderingPreferenceRevision = self.lastCommittedRenderingPreferenceRevision
                        if deferredCandidatePrefs != committedPrefs
                            || deferredCandidatePrefRevision > self.lastCommittedRenderingPreferenceRevision {
                            if wasDismissedForThisRevision {
                                self.dismissedDeferredPreferenceRevision = max(
                                    self.dismissedDeferredPreferenceRevision ?? 0,
                                    deferredCandidatePrefRevision
                                )
                                self.suppressedDeferredPreferenceRevision = nil
                            } else {
                                self.suppressedDeferredPreferenceRevision = max(
                                    self.suppressedDeferredPreferenceRevision ?? 0,
                                    deferredCandidatePrefRevision
                                )
                                self.dismissedDeferredPreferenceRevision = nil
                            }
                        }
                    }
                    self.restoreCommittedDisplayStateAfterCancelledUpdate()
                    if wasDismissedForThisRevision {
                        owner.settle(.cancelled)
                        self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                        return
                    }
                    let deferredIncident = self.errorRegistry.nativeFailure(
                        failureKind,
                        error: NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT)),
                        stage: "selection-deferred",
                        forGeneration: feedbackGeneration,
                        settingsOverrides: settingsOverrides
                    )
                    let capturedDeferredRevision = deferredCandidateRevision
                    let capturedDeferredPrefRevision = deferredCandidatePrefRevision
                    weak var mountedNotice: IncidentNotice?
                    mountedNotice = IncidentNotice.attach(
                        to: self.view,
                        incident: deferredIncident,
                        guidance: "Preview update paused while text is selected. Reload when ready to apply the latest changes.",
                        recoveryTitle: "Reload",
                        recovery: { [weak self] in
                            mountedNotice?.removeFromSuperview()
                            self?.reloadFileManually()
                        },
                        dismissesOnRecovery: false,
                        onDismiss: { [weak self] in
                            guard let self else { return }
                            let dismissedRev = capturedDeferredRevision ?? self.suppressedDeferredRevision
                            self.dismissedDeferredRevision = dismissedRev
                            self.suppressedDeferredRevision = nil
                            self.suppressedDeferredBaselineRevision = nil
                            if let activeOwner = self.activeRenderOwner,
                               !activeOwner.isSettled,
                               let dismissedRev,
                               self.stagedCommittedSnapshot?.revision == dismissedRev {
                                activeOwner.dismissedWhileDeferred = true
                            }
                            if let supPrefRev = self.suppressedDeferredPreferenceRevision ?? (capturedDeferredPrefRevision > self.lastCommittedRenderingPreferenceRevision ? capturedDeferredPrefRevision : nil) {
                                self.dismissedDeferredPreferenceRevision = max(
                                    self.dismissedDeferredPreferenceRevision ?? 0,
                                    supPrefRev
                                )
                                self.suppressedDeferredPreferenceRevision = nil
                            }
                        }
                    )
                    owner.settle(.cancelled)
                    self.flushPendingPreferenceReRenderIfNeeded(forDocGen: capturedDocGen)
                }
                let cancelScript = """
                (function() {
                    if (typeof window.cancelPendingRender === 'function') {
                        return window.cancelPendingRender('\(feedbackGeneration)');
                    }
                    return { cancelled: false, committed: false };
                })();
                """
                if let runner = self.evalScriptRunnerForTesting {
                    runner(cancelScript, handleCancelReply)
                } else {
                    currentWebView.evaluateJavaScript(cancelScript, completionHandler: handleCancelReply)
                }
            }
            let shouldProbeSelection = allowSelectionDeferral && !currentWebView.isHidden && (self.asyncScriptRunnerForTesting == nil || self.evalScriptRunnerForTesting != nil)
            if shouldProbeSelection {
                var probeSettled = false
                owner.armSelectionProbe(timeout: probeTimeoutSeconds) {
                    guard !probeSettled else { return }
                    probeSettled = true
                    failForTimeout()
                }
                let maxCycles = max(1, self.maxSelectionDeferralCyclesForTesting ?? self.defaultMaxSelectionDeferralCycles)
                let handleProbeReply: (Any?, Error?) -> Void = { [weak self, weak currentWebView, weak owner] value, error in
                    guard let self, let owner,
                          !probeSettled,
                          self.activeRenderOwner === owner,
                          !owner.isSettled else { return }
                    probeSettled = true
                    owner.cancelSelectionProbe()
                    // Use strict typed status decoding (Q22-13) and enforce a bounded selection
                    // deferral budget so a stuck render cannot extend forever (Q22-18).
                    if error == nil, let status = QuickLookFollowStatus.decode(value, requirePaused: false) {
                        if status.hasSelectionOrCopy {
                            if selectionDeferralCycle < maxCycles, let currentWebView {
                                self.scheduleRenderDeadline(
                                    owner: owner,
                                    currentWebView: currentWebView,
                                    capturedDocGen: capturedDocGen,
                                    capturedRenderVersion: capturedRenderVersion,
                                    capturedURL: capturedURL,
                                    feedbackGeneration: feedbackGeneration,
                                    renderDeadlineSeconds: renderDeadlineSeconds,
                                    probeTimeoutSeconds: probeTimeoutSeconds,
                                    failureKind: failureKind,
                                    settingsOverrides: settingsOverrides,
                                    discardStagedOnTimeout: discardStagedOnTimeout,
                                    allowSelectionDeferral: allowSelectionDeferral,
                                    selectionDeferralCycle: selectionDeferralCycle + 1
                                )
                            } else {
                                settleSelectionDeferredNonDestructively()
                            }
                            return
                        }
                        failForTimeout()
                        return
                    }
                    // Malformed selection status during deadline check: settle non-destructively so
                    // we neither destroy an unknown live selection nor hang indefinitely (Q22-13, Q22-18).
                    if value != nil {
                        settleSelectionDeferredNonDestructively()
                    } else {
                        failForTimeout()
                    }
                }
                let probeScript = "window.quickLookFollowStatus ? window.quickLookFollowStatus() : null;"
                if let runner = self.evalScriptRunnerForTesting {
                    runner(probeScript, handleProbeReply)
                } else {
                    currentWebView.evaluateJavaScript(probeScript, completionHandler: handleProbeReply)
                }
            } else {
                failForTimeout()
            }
        }
    }
    
    /// R42 F-12 & R43 F-03: True once the current load navigation generation has already expired
    /// on handshake timeout or been marked for reload until a fresh navigation starts.
    private var isCurrentNavigationExpiredForReload: Bool {
        timedOutNavigationGeneration == loadNavigationGeneration || rendererNeedsReload
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, !syntheticWebViewLoadedForTesting else { return }
        // R42 F-12: Ignore late callbacks for a navigation generation that already expired on
        // handshake timeout until a fresh load/reload explicitly starts.
        guard !isCurrentNavigationExpiredForReload else { return }
        os_log("🔵 WebView didFinish navigation (handshakeReceived=%{public}@)", log: logger, type: .debug, didReceiveHandshakeForCurrentLoad ? "true" : "false")
        // Do not clobber a rendererReady handshake that arrived before didFinish; keep existing load deadline active (S5-04).
        if !didReceiveHandshakeForCurrentLoad {
            isWebViewLoaded = false
            isSearchReady = false
            if handshakeWorkItem == nil {
                startHandshakeTimeout(for: webView, navigationGeneration: loadNavigationGeneration)
            }
        }
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView, !syntheticWebViewLoadedForTesting else { return }
        guard !isCurrentNavigationExpiredForReload else { return }
        os_log("🔵 WebView didStartProvisionalNavigation (resetting state)", log: logger, type: .debug)
        if let navigation {
            activeRendererNavigation = navigation
        }
        didReceiveHandshakeForCurrentLoad = false
        isWebViewLoaded = false
        isSearchReady = false
        // Preserve (or start) the load+handshake deadline so a stall between didStart and didFinish times out (S5-04).
        if handshakeWorkItem == nil {
            startHandshakeTimeout(for: webView, navigationGeneration: loadNavigationGeneration)
        }
    }
    
    /// Common loss handler shared by navigation failures and WebContent process termination so
    /// active render owners are retired, busy flags cleared, telemetry paused, and pending work
    /// settled exactly once (Q22-20).
    private func handleRendererLoss(error: Error? = nil) {
        activeRendererNavigation = nil
        cancelHandshakeTimeout()
        // R43 F-04: Capture any forced reload queued on the active read BEFORE `stopFollowing()` /
        // `cancelActiveRead()` retire that owner so renderer loss settles it as `.failed`.
        let queuedForcedReloads = activeReloadReadOwner?.takeQueuedForcedReload().completions ?? []
        // Retire active render owner (with `.failed` outcome) and settle any in-flight image
        // analysis reload callback immediately as `.failed` instead of stranding it (Q22-20, Q23-12).
        cancelImageAnalysisTimeout(settlementOutcome: .failed)
        let lostOwner = activeRenderOwner
        activeRenderOwner = nil
        if let staged = stagedCommittedSnapshot {
            discardStagedCandidate(generation: staged.generation)
        }
        rendererNeedsReload = true
        syntheticWebViewLoadedForTesting = false
        didReceiveHandshakeForCurrentLoad = false
        isWebViewLoaded = false
        isSearchReady = false
        usageReady = false
        usage.pauseForRendererLoss()
        stopFollowing()
        renderVersion.next()
        cancelActiveRead()
        diagramExportBridge.cancelAll()
        clearRenderBusy()
        lostOwner?.settle(.failed)
        finishPendingManualReloads(outcome: .failed, extraCompletions: queuedForcedReloads)
        // Q30-06: Settle any queued Find bound to the failing preparation on main before completion
        // so a later Reload never unexpectedly fires an abandoned earlier Command-F!
        pendingSearchRequest = false
        pendingSearchRequestBoundToDocument = false
        showFailure(.renderer, error: error)
        finishPendingPrepare(nil)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        // R43 F-03: Reject late navigation failures after the current load generation already expired.
        guard !isCurrentNavigationExpiredForReload else { return }
        if let navigation, let active = activeRendererNavigation, navigation !== active { return }
        let nsError = error as NSError
        os_log("🔴 WebView didFail navigation (domain=%{public}@ code=%ld)", log: logger, type: .error, nsError.domain, nsError.code)
        handleRendererLoss(error: error)
    }
    
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        // R43 F-03: Reject late provisional navigation failures after the current load generation already expired.
        guard !isCurrentNavigationExpiredForReload else { return }
        if let navigation, let active = activeRendererNavigation, navigation !== active { return }
        let nsError = error as NSError
        os_log("🔴 WebView didFailProvisionalNavigation (domain=%{public}@ code=%ld)", log: logger, type: .error, nsError.domain, nsError.code)
        handleRendererLoss(error: error)
    }
    
    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard navigationAction.navigationType == .linkActivated,
              let url = navigationAction.request.url else {
            let allowed = WebRendererHost.allowsNonLinkNavigation(
                url: navigationAction.request.url,
                isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true
            )
            decisionHandler(allowed ? .allow : .cancel)
            return
        }
        
        os_log("🔵 Link clicked: %{private}@", log: logger, type: .debug, url.absoluteString)
        os_log("🔵   - scheme: %{private}@, isFileURL: %{public}@, path: %{private}@",
               log: logger, type: .debug,
               url.scheme ?? "nil",
               url.isFileURL ? "YES" : "NO",
               url.path)
        
        if let fragment = url.fragment, !fragment.isEmpty {
            var urlComponents = URLComponents(url: url, resolvingAgainstBaseURL: false)
            urlComponents?.fragment = nil
            let targetPath = urlComponents?.url?.absoluteString ?? ""
            
            var currentComponents = webView.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            currentComponents?.fragment = nil
            let currentPath = currentComponents?.url?.absoluteString ?? ""
            
            let isSameDocument = targetPath.isEmpty || currentPath == targetPath || url.scheme == nil
            
            if isSameDocument {
                os_log("🔵 Same-document anchor link, letting JavaScript handle it", log: logger, type: .debug)
                decisionHandler(.cancel)
                return
            }
        }
        
        if url.scheme == "http" || url.scheme == "https" {
            openExternalHTTPURL(url)
            decisionHandler(.cancel)
            return
        }
        
        if url.isFileURL {
            os_log("🔵 Blocking local file link in QuickLook native navigation delegate: %{private}@",
                   log: logger, type: .debug, url.path)
            showLinkUnsupportedToast()
            decisionHandler(.cancel)
            return
        }
        
        os_log("🔵 Blocking unhandled link scheme: %{private}@", log: logger, type: .debug, url.scheme ?? "nil")
        decisionHandler(.cancel)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Ignore late termination callbacks from a retired WebView after forced rebuild (Q22-19).
        guard webView === self.webView else { return }
        os_log("🔴 WebContent process terminated! Clearing ready state and showing recovery.", log: logger, type: .error)
        handleRendererLoss(error: nil)
    }
    
    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // Gate ALL script message deliveries on the active WebView and its userContentController so
        // an in-flight callback from a retired WebView cannot alter the replacement renderer (Q22-19).
        guard let activeWebView = self.webView,
              userContentController === activeWebView.configuration.userContentController,
              RendererBridgePolicy.accepts(message, expectedWebView: activeWebView) else { return }
        if message.name == "domCommitted" {
            if let body = message.body as? [String: Any],
               let generation = body["generation"] as? String, !generation.isEmpty {
                let incomingVersion = (body["renderVersion"] as? NSNumber)?.intValue
                commitDOMGeneration(generation, renderVersion: incomingVersion)
            }
            return
        }
        if message.name == "selectionCopy" {
            let gen = activeCopyGeneration.isEmpty ? errorRegistry.scope.uuidString : activeCopyGeneration
            blockCopyBridge.handle(message, generation: gen,
                                   enabled: selectionCopyEnabled && view.window != nil && !view.isHidden)
            return
        }
        if message.name == "diagramAction" {
            let generation = errorRegistry.scope.uuidString
            let capturedDocGen = documentGeneration
            let canOpenInHostApp = !isObservedBeyondAppLimit
            let requiresLiveRecheck = requiresLiveSizeRecheckForHandoff
            let needsFreshPreflight: Bool
            switch previewFileSizeState {
            case .unstable, .unknown, .failed:
                needsFreshPreflight = true
            case .stable:
                needsFreshPreflight = requiresLiveRecheck
            }
            let preflight: ((URL, @escaping (DiagramOpenPreflightOutcome) -> Void) -> Void)? = needsFreshPreflight
                ? { [weak self] url, finish in
                    guard let self else {
                        finish(.failed(CocoaError(.userCancelled)))
                        return
                    }
                    self.preflightDiagramOpenForReading(
                        url: url,
                        capturedDocGen: capturedDocGen,
                        generation: generation,
                        completion: finish
                    )
                }
                : nil
            diagramExportBridge.handle(
                message,
                generation: generation,
                fileURL: currentURL,
                quickLook: true,
                canOpenInHostApp: canOpenInHostApp,
                preflightOpenForReading: preflight,
                noticeHostView: view,
                isCurrent: { [weak self] in self?.errorRegistry.scope.uuidString == generation },
                reload: { [weak self] in self?.reloadFileManually() }
            )
            return
        }
        if message.name == "readingJourney" {
            // R59 Q-F08, R60 Q-F01 & R61 Q-F04: Only mark user interaction after generation &
            // document ID validation succeeds AND the message represents a real user scroll/zoom/
            // jump rather than the renderer's automatic initial-render save. Suppress automatic
            // saves while either a hydrated ReadingJourney snapshot or a legacy scroll fallback is
            // still pending for this document generation.
            let activeCanonical = committedDocumentCanonicalPath ?? currentDocumentCanonicalPath
            let hasPendingRestoreSnapshot = appliedReadingSnapshotDocGen != documentGeneration
                && userInteractedReadingDocGen != documentGeneration
                && !committedShowsTailWindow
                && !showsTailWindow
                && !followState.enabled
                && (activeCanonical.flatMap { ReadingJourneyStore.shared.state(canonicalPath: $0) } != nil)
            let hasPendingLegacyFallback = hasPendingLegacyScrollFallback(
                forCanonicalPath: activeCanonical,
                docGen: documentGeneration
            )
            let outcome = ReadingJourneyBridge.handle(
                message,
                url: currentURL,
                canonicalPath: activeCanonical,
                generation: errorRegistry.scope.uuidString,
                allowNavigation: false,
                allowSave: !committedShowsTailWindow && !showsTailWindow && !followState.enabled,
                suppressAutomaticSave: hasPendingRestoreSnapshot || hasPendingLegacyFallback,
                allowSynchronousPathResolution: false
            )
            if outcome.isUserInteraction {
                userInteractedReadingDocGen = documentGeneration
                legacyScrollFallbackResolvedDocGen = documentGeneration
                cancelPendingLegacyScrollFallback()
            }
            return
        }
        if message.name == "blockCopy" {
            let gen = activeCopyGeneration.isEmpty ? errorRegistry.scope.uuidString : activeCopyGeneration
            // Bind block-copy handling to the render-committed preference snapshot so buttons
            // rendered in this view stay consistent until the next render/Reload (Q16-13).
            blockCopyBridge.handle(message, generation: gen, enabled: committedShowCopyButtons && currentPreviewMode != .compact)
            return
        }
        if message.name == "errorFeedback" { errorRegistry.handle(message.body); return }
        if message.name == "logger", let body = message.body as? String {
            os_log("🟢 JS Log: %{private}@", log: logger, type: .debug, body)
            
            if body == "rendererReady" {
                // R43 F-03: Reject late handshakes once the current load generation has already
                // expired or been marked for reload until a fresh navigation starts.
                if suppressRendererReadyForTesting || syntheticWebViewLoadedForTesting || isCurrentNavigationExpiredForReload || (didReceiveHandshakeForCurrentLoad && isWebViewLoaded) {
                    return
                }
                os_log("🟢 Renderer Handshake Received!", log: logger, type: .default)
                cancelHandshakeTimeout()
                
                didReceiveHandshakeForCurrentLoad = true
                isWebViewLoaded = true
                logDiagnosticStage(.handshake)
                // Apply preserved/initial reading zoom once JS is ready; explicit per-document snapshot takes precedence (S5-07).
                if let activeWebView = webView {
                    let hasSavedSnapshot = currentDocumentCanonicalPath.flatMap { ReadingJourneyStore.shared.state(canonicalPath: $0) } != nil
                    if let targetZoom = pendingZoomToApplyAfterHandshake {
                        pendingZoomToApplyAfterHandshake = nil
                        if !hasSavedSnapshot {
                            activeWebView.applyHydratedGlobalZoom(targetZoom)
                        }
                    } else if !hasSavedSnapshot && activeWebView.readingZoom != 1.0 {
                        activeWebView.applyHydratedGlobalZoom(activeWebView.readingZoom)
                    }
                }
                // Q35-01: Only push pre-render `setQuickLookFollow` directly at handshake if no
                // initial render is about to announce `setFeedbackGeneration(..., { sameDocument: false })`
                // (otherwise `renderPendingMarkdown` applies the live Follow state right after the
                // generation announcement so JS never clears the queued toggle).
                if hasCommittedUsableRenderForCurrentDocument {
                    let followEnabled = followState.enabled ? "true" : "false"
                    let syncScript = "window.setQuickLookFollow && window.setQuickLookFollow(\(followEnabled));"
                    if let runner = evalScriptRunnerForTesting {
                        runner(syncScript) { _, _ in }
                    } else {
                        webView?.evaluateJavaScript(syncScript, completionHandler: nil)
                    }
                }
                if followState.enabled && pollingTimer == nil && !initialPreparationInFlight {
                    startPollingTimer()
                }
                // If Follow was stopped while a replacement head read is already in flight to replace
                // a buffered tail window, let that head read perform the first visible render (Q19-03).
                if !followState.enabled && showsTailWindow && isFileReadInFlight {
                    return
                }
                let queued = pendingHandshakeReloadCompletions
                pendingHandshakeReloadCompletions.removeAll()
                renderCurrentMode { ok in
                    for cb in queued { cb(ok) }
                }
            }
        } else if message.name == "readingToolsLayout" {
            themeTrailingConstraint?.constant = -ReadingToolbarLayout.trailingInset(body: message.body, zoom: 1)
            view.needsLayout = true
        } else if message.name == "linkClicked", let href = message.body as? String {
            os_log("🔵 Link clicked from JS: %{private}@", log: logger, type: .debug, href)
            handleLinkClick(href: href)
        }
    }
    
    private func handleLinkClick(href: String) {
        if href == GitHubStar.repository.absoluteString {
            let capturedDocGen = documentGeneration
            let capturedURL = currentURL
            let opener: (@escaping (SearchLaunchOutcome) -> Void) -> Void
            if let outcomeOpener = githubRepositoryOutcomeOpenerForTesting {
                opener = outcomeOpener
            } else if let boolOpener = githubRepositoryOpenerForTesting {
                opener = { done in boolOpener { ok in done(ok ? .confirmed : .failed) } }
            } else {
                opener = SearchLaunchClient.openGitHubRepositoryWithOutcome
            }
            var settled = false
            opener { [weak self] outcome in
                guard !settled else { return }
                settled = true
                guard let self,
                      self.documentGeneration == capturedDocGen,
                      self.currentURL == capturedURL else { return }
                switch outcome {
                case .confirmed, .confirmedTrackingPending:
                    os_log("GitHub repository browser handoff: SUCCESS", log: self.logger, type: .default)
                case .unconfirmedTimeout:
                    os_log("GitHub repository browser handoff: UNCONFIRMED_TIMEOUT", log: self.logger, type: .default)
                    let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                    // R42 F-20: Record timeout phase alongside `github-open` so notice title,
                    // accessibility label, and diagnostic payload announce an unconfirmed launch.
                    let incident = self.errorRegistry.nativeFailure(.browser, phase: .timeout, error: timeoutErr, stage: "github-open")
                    IncidentNotice.attachCopyLinkFailure(
                        to: self.view,
                        incident: incident,
                        text: GitHubStar.repository.absoluteString,
                        guidance: "GitHub did not confirm opening in time. If the page does not appear, copy the link to open it manually."
                    )
                    self.showToast(
                        message: NSLocalizedString("Opening GitHub was not confirmed", comment: "GitHub support browser unconfirmed timeout"),
                        hint: GitHubStar.repository.absoluteString,
                        iconName: "info.circle.fill"
                    )
                case .failed:
                    os_log("GitHub repository browser handoff: FAILED", log: self.logger, type: .default)
                    // Offer Copy Link targeting the GitHub repository URL instead of opening/revealing currentURL (Q10-10).
                    let incident = self.errorRegistry.nativeFailure(.browser)
                    IncidentNotice.attachCopyLinkFailure(
                        to: self.view,
                        incident: incident,
                        text: GitHubStar.repository.absoluteString
                    )
                    self.showToast(
                        message: NSLocalizedString("Could not open GitHub", comment: "GitHub support browser error"),
                        hint: GitHubStar.repository.absoluteString,
                        iconName: "info.circle.fill"
                    )
                }
            }
            return
        }
        let trimmedHref = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerHref = trimmedHref.lowercased()
        let isExplicitWebLink = lowerHref.hasPrefix("http://") || lowerHref.hasPrefix("https://")
        let isSchemeRelativeWebLink = trimmedHref.hasPrefix("//")
        if isExplicitWebLink || isSchemeRelativeWebLink {
            let candidateWebHref: String?
            if isSchemeRelativeWebLink {
                // R44 F-07: Normalize valid scheme-relative URLs (`//example.org/guide`) via the
                // shared non-local classifier to HTTPS instead of routing them to local-file recovery.
                switch LinkNavigation.classifyNonLocalHref(trimmedHref) {
                case .externalURL(let normalizedURL):
                    candidateWebHref = normalizedURL.absoluteString
                default:
                    candidateWebHref = nil
                }
            } else {
                candidateWebHref = trimmedHref
            }
            if let candidateWebHref,
               let components = URLComponents(string: candidateWebHref),
               let scheme = components.scheme?.lowercased(),
               (scheme == "http" || scheme == "https"),
               let host = components.host, !host.isEmpty,
               let url = components.url {
                openExternalHTTPURL(url)
            } else {
                // R41 F-17 & R44 F-07: Malformed web links (e.g. non-numeric port, unclosed IPv6
                // host, or malformed `///...` / `//` scheme-relative href) must surface a contextual
                // `.link` incident with Copy Link using the original text.
                let incident = errorRegistry.nativeFailure(.link, reason: .invalidInput, stage: "open-link")
                IncidentNotice.attachCopyLinkFailure(
                    to: view,
                    incident: incident,
                    text: trimmedHref
                )
                showToast(
                    message: ErrorFeedback.text(FailureKind.link.title),
                    hint: ErrorFeedback.text(FailureKind.link.guidance),
                    iconName: "exclamationmark.triangle.fill",
                    duration: 6
                )
            }
            return
        }
        
        os_log("🔵 Local file link clicked: %{private}@", log: logger, type: .debug, href)
        showLinkUnsupportedToast()
    }

    private func openExternalHTTPURL(_ url: URL) {
        os_log("🔵 Opening external URL: %{private}@", log: logger, type: .debug, url.absoluteString)
        let opener = externalURLOpenerForTesting ?? { NSWorkspace.shared.open($0) }
        let success = opener(url)
        os_log("🔵 External URL open result: %{public}@", log: logger, type: .debug, success ? "SUCCESS" : "FAILED")
        if !success {
            os_log("🔴 Failed to open external HTTP(S) URL in QuickLook Extension", log: logger, type: .error)
            let incident = errorRegistry.nativeFailure(.browser)
            IncidentNotice.attachCopyLinkFailure(
                to: view,
                incident: incident,
                text: url.absoluteString
            )
            showToast(
                message: ErrorFeedback.text(FailureKind.browser.title),
                hint: ErrorFeedback.text(FailureKind.browser.guidance),
                iconName: "exclamationmark.triangle.fill",
                duration: 6
            )
        }
    }
    
    private let toastPresenter = QuickLookToastPresenter()
    
    private func showLinkUnsupportedToast() {
        let requiresLiveRecheck = requiresLiveSizeRecheckForHandoff
        // Q34-04, R42 F-10: When Follow is paused or suspended on a previously >32 MiB file, check
        // the live file size on disk first so rotated/shrunk files offer Open in FluxMarkdown.
        if requiresLiveRecheck, isObservedBeyondAppLimit, let url = currentURL {
            let capturedDocGen = documentGeneration
            let capturedReadEpoch = previewReadEpoch
            let capturedSizeEpoch = previewSizeObservationEpoch
            let pathKey = url.standardizedFileURL.path
            let knownOriginallySymlink = currentURLOriginallySymlink
            let metadataLookup = metadataLookupForTesting
            let revLookup = readingLimitRecheckForTesting
            let timeoutSeconds = fileReadTimeoutIntervalForTesting ?? fileReadTimeoutInterval
            readingLimitRecheckTokenCounter &+= 1
            let recheckToken = readingLimitRecheckTokenCounter
            let presentResolvedLinkFailure: () -> Void = { [weak self] in
                guard let self, self.documentGeneration == capturedDocGen, self.currentURL == url else { return }
                self.showFailure(.link)
                let hint = self.isObservedBeyondAppLimit
                    ? ErrorFeedback.text(PreviewLimitNotice.revealGuidance)
                    : NSLocalizedString("Use Open in FluxMarkdown above to open this document and follow links.", comment: "Toast hint message")
                self.showToast(
                    message: NSLocalizedString("QuickLook preview does not support link navigation", comment: "Toast message when link clicked in QuickLook"),
                    hint: hint,
                    iconName: "info.circle.fill"
                )
            }
            var settled = false
            let finishLinkSizeCheck: (Result<UInt64, Error>, UInt64?) -> Void = { [weak self] result, preDeliverySizeEpoch in
                guard !settled else { return }
                settled = true
                guard let self, self.documentGeneration == capturedDocGen, self.currentURL == url else { return }
                let observedEpoch = preDeliverySizeEpoch ?? self.previewSizeObservationEpoch
                if observedEpoch == capturedSizeEpoch && self.previewReadEpoch == capturedReadEpoch,
                   case .success(let freshSize) = result {
                    self.previewFileSize = freshSize
                    self.previewSizeObservationEpoch &+= 1
                    self.previewFileSizeState = freshSize > UInt64(BoundedFileReader.documentLimit)
                        ? .unstable(lastObserved: freshSize)
                        : .stable(freshSize)
                }
                presentResolvedLinkFailure()
            }
            if let existingProbe = activePhysicalReadingLimitProbes.first(where: {
                $0.docGen == capturedDocGen
                    && $0.pathKey == pathKey
                    && $0.startReadEpoch == capturedReadEpoch
                    && $0.startSizeEpoch == capturedSizeEpoch
            }) {
                existingProbe.attachWaiter(ownerKey: "link-recovery:\(recheckToken)", token: recheckToken, timeout: timeoutSeconds, handler: finishLinkSizeCheck)
                return
            }
            let maxCap = max(1, maxPhysicalReadingLimitProbesForTesting ?? defaultMaxPhysicalReadingLimitProbes)
            guard tryAcquireReadingLimitProbeSlot(maxCap: maxCap) else {
                presentResolvedLinkFailure()
                return
            }
            let probe = ActivePhysicalReadingLimitProbe(
                docGen: capturedDocGen,
                pathKey: pathKey,
                startReadEpoch: capturedReadEpoch,
                startSizeEpoch: capturedSizeEpoch
            )
            probe.onAllWaitersRetired = { [weak self, weak probe] in
                guard let self, let probe else { return }
                self.retireReadingLimitProbeToStalled(probe)
            }
            activePhysicalReadingLimitProbes.append(probe)
            probe.attachWaiter(ownerKey: "link-recovery:\(recheckToken)", token: recheckToken, timeout: timeoutSeconds, handler: finishLinkSizeCheck)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result<UInt64, Error> {
                    if let revLookup {
                        return try revLookup(url)
                    }
                    let rejectSymlink = self?.resolveRejectSymlinkOffMain(
                        knownOriginallySymlink: knownOriginallySymlink,
                        url: url,
                        capturedDocGen: capturedDocGen,
                        metadataLookup: metadataLookup
                    ) ?? !(knownOriginallySymlink ?? false)
                    return try PreviewFileReader.revision(at: url, rejectSymlink: rejectSymlink).size
                }
                if let self {
                    self.finishReadingLimitProbeSlot(probe)
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.activePhysicalReadingLimitProbes.removeAll { $0 === probe }
                    probe.deliver(result, preDeliverySizeEpoch: self.previewSizeObservationEpoch)
                }
            }
            return
        }
        showFailure(.link)
        let hint: String
        if isObservedBeyondAppLimit {
            hint = ErrorFeedback.text(PreviewLimitNotice.revealGuidance)
        } else {
            hint = NSLocalizedString("Use Open in FluxMarkdown above to open this document and follow links.", comment: "Toast hint message")
        }
        showToast(
            message: NSLocalizedString("QuickLook preview does not support link navigation", comment: "Toast message when link clicked in QuickLook"),
            hint: hint,
            iconName: "info.circle.fill"
        )
    }

    private func showToolbarFeedbackToast(_ message: String, iconName: String = "checkmark.circle.fill") {
        showToast(message: message, hint: nil, iconName: iconName)
    }

    @discardableResult
    private func showToast(message: String, hint: String?, iconName: String, duration: TimeInterval = 3, isSearchToast: Bool = false) -> UInt64 {
        let capturedDocGen = documentGeneration
        let token = toastPresenter.show(in: view, message: message, hint: hint, iconName: iconName, duration: duration) { [weak self] in
            self?.documentGeneration == capturedDocGen
        }
        activeSearchToastToken = isSearchToast ? token : nil
        return token
    }
    
    private func startHandshakeTimeout(for targetWebView: WKWebView? = nil, navigationGeneration: UInt64? = nil) {
        cancelHandshakeTimeout()
        
        if isWebViewLoaded { return }
        let expectedWebView = targetWebView ?? webView
        let expectedNavGen = navigationGeneration ?? loadNavigationGeneration
        if timedOutNavigationGeneration == expectedNavGen { return }
        let timeoutSeconds = handshakeTimeoutIntervalForTesting ?? handshakeTimeoutInterval
        
        let item = DispatchWorkItem { [weak self, weak expectedWebView] in
            guard let self = self else { return }
            guard self.webView === expectedWebView,
                  self.loadNavigationGeneration == expectedNavGen,
                  !self.isWebViewLoaded else { return }
            self.handshakeWorkItem = nil
            self.timedOutNavigationGeneration = expectedNavGen
            self.logDiagnosticStage(.handshakeTimeout)
            os_log("🔴 Renderer Handshake Timeout (%{public}.1fs)! Showing non-destructive error.", log: self.logger, type: .error, timeoutSeconds)
            self.activeRendererNavigation = nil
            self.rendererNeedsReload = true
            // R43 F-04: Capture any forced reload queued on the active read BEFORE `stopFollowing()` /
            // `cancelActiveRead()` retire it so handshake timeout settles those callers as `.failed`.
            let queuedForcedReloads = self.activeReloadReadOwner?.takeQueuedForcedReload().completions ?? []
            self.stopFollowing()
            self.renderVersion.next()
            self.cancelActiveRead()
            self.diagramExportBridge.cancelAll()
            self.finishPendingManualReloads(outcome: .failed, extraCompletions: queuedForcedReloads)
            // Q30-06: Clear any queued Find bound to the expiring preparation before completion.
            self.pendingSearchRequest = false
            self.pendingSearchRequestBoundToDocument = false
            // Q34-11: Capture explicit timeout phase, code, and stage for handshake expiration.
            let handshakeTimeoutError = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            self.showFailure(.renderer, phase: .timeout, error: handshakeTimeoutError, stage: "load-renderer")
            self.finishPendingPrepare(nil)
        }
        
        self.handshakeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
        os_log("🔵 Started handshake timer (%.1fs)", log: logger, type: .debug, timeoutSeconds)
    }
    
    private func cancelHandshakeTimeout() {
        if let item = handshakeWorkItem {
            item.cancel()
            handshakeWorkItem = nil
            os_log("🔵 Cancelled handshake timer", log: logger, type: .debug)
        }
    }
    
    private func startResizeTracking() {
        resizeTrackingWorkItem?.cancel()
        isResizeTrackingEnabled = false
        didUserResizeSinceOpen = false
        sawLiveResizeStartForWindow = nil
        fullScreenTransitionWindowID = nil
        // Reset cached size from any preceding preview on controller reuse so an early live resize
        // never saves the previous document's dimensions (Q8-13).
        currentSize = nil

        let item = DispatchWorkItem { [weak self] in
            self?.isResizeTrackingEnabled = true
            os_log("🔵 Resize tracking enabled", log: self?.logger ?? .default, type: .debug)
        }

        resizeTrackingWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    /// Enables live-resize tracking immediately in unit tests without sleeping 2 seconds (B5-39).
    internal func enableResizeTrackingForTesting() {
        resizeTrackingWorkItem?.cancel()
        resizeTrackingWorkItem = nil
        isResizeTrackingEnabled = true
    }
    
    private func setupWindowResizeObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillStartLiveResize),
            name: NSWindow.willStartLiveResizeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidEndLiveResize),
            name: NSWindow.didEndLiveResizeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillEnterFullScreen),
            name: NSWindow.willEnterFullScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidEnterFullScreen),
            name: NSWindow.didEnterFullScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillExitFullScreen),
            name: NSWindow.willExitFullScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidExitFullScreen),
            name: NSWindow.didExitFullScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(readingJourneyDidChange),
            name: ReadingJourneyStore.changed,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(systemInterfaceStyleDidChange),
            name: AppearancePreference.systemInterfaceStyleDidChangeNotification,
            object: appearancePreferences
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(systemAppearanceDidChange),
            name: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil
        )

        #if DEBUG
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidChangeScreen),
            name: NSWindow.didChangeScreenNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidChangeBackingProperties),
            name: NSWindow.didChangeBackingPropertiesNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidChangeScreenParameters),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        #endif
    }

    @objc private func windowDidEndLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == self.view.window else {
            return
        }

        let windowId = ObjectIdentifier(window)

        guard Self.shouldTrackWindowSize(
            styleMask: window.styleMask,
            isFullScreenTransitionInProgress: isFullScreenTransitionInProgress(for: window),
            windowFrame: window.frame,
            visibleScreenFrame: window.screen?.visibleFrame
        ) else {
            sawLiveResizeStartForWindow = nil
            os_log("📊 [windowDidEndLiveResize] Skipping save - full-screen transition", log: logger, type: .default)
            return
        }

        // Only save if we previously observed a matching start event for this window.
        // This prevents saving sizes from programmatic/animated resizes.
        guard sawLiveResizeStartForWindow == windowId else {
            os_log("📊 [windowDidEndLiveResize] Skipping save - no matching start event for this window", log: logger, type: .default)
            // Reset flag to prevent false positives from mismatched events
            sawLiveResizeStartForWindow = nil
            return
        }

        didUserResizeSinceOpen = true
        // Prefer the current validated view bounds when an early live resize completes before the
        // initial 2s tracking guard finishes, avoiding both lost gestures and stale cached sizes (Q8-13).
        let liveBoundsSize = self.view.bounds.size
        let measuredSize: NSSize?
        if Self.isSizeValidForPersistence(liveBoundsSize) {
            self.currentSize = liveBoundsSize
            measuredSize = liveBoundsSize
        } else if let cached = self.currentSize, Self.isSizeValidForPersistence(cached) {
            measuredSize = cached
        } else {
            measuredSize = nil
        }
        if let size = measuredSize {
            self.lastUserResizedSize = size
            os_log("📊 [windowDidEndLiveResize] Saving size: %.0fx%.0f", log: logger, type: .default, size.width, size.height)
            appearancePreferences.quickLookSize = size
        } else {
            os_log("📊 [windowDidEndLiveResize] Skipping save - size too small or nil", log: logger, type: .default)
        }

        // Reset flag after processing end event
        sawLiveResizeStartForWindow = nil

        #if DEBUG
        logScreenEnvironment(context: "windowDidEndLiveResize")
        #endif
    }

    @objc private func windowWillStartLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == self.view.window else {
            return
        }
        // Record the live-resize start for ordinary non-full-screen windows even if the initial
        // frame fills the visible screen bounds; apply geometric screen-fill exclusion to the final
        // frame on end/close so shrinking a screen-filling window saves its new size (Q21-09).
        guard Self.shouldTrackWindowSize(
            styleMask: window.styleMask,
            isFullScreenTransitionInProgress: isFullScreenTransitionInProgress(for: window)
        ) else {
            sawLiveResizeStartForWindow = nil
            os_log("📊 [windowWillStartLiveResize] Ignoring full-screen transition", log: logger, type: .default)
            return
        }
        sawLiveResizeStartForWindow = ObjectIdentifier(window)
        os_log("📊 [windowWillStartLiveResize] Window starting live resize", log: logger, type: .default)

        #if DEBUG
        logScreenEnvironment(context: "windowWillStartLiveResize")
        #endif
    }

    static func shouldTrackWindowSize(
        styleMask: NSWindow.StyleMask,
        isFullScreenTransitionInProgress: Bool,
        windowFrame: CGRect? = nil,
        visibleScreenFrame: CGRect? = nil
    ) -> Bool {
        QuickLookWindowSizing.shouldTrackWindowSize(
            styleMask: styleMask,
            isFullScreenTransitionInProgress: isFullScreenTransitionInProgress,
            windowFrame: windowFrame,
            visibleScreenFrame: visibleScreenFrame
        )
    }

    @objc private func windowWillEnterFullScreen(_ notification: Notification) {
        setFullScreenTransition(true, notification: notification, context: "willEnter")
    }

    @objc private func windowDidEnterFullScreen(_ notification: Notification) {
        setFullScreenTransition(false, notification: notification, context: "didEnter")
    }

    @objc private func windowWillExitFullScreen(_ notification: Notification) {
        setFullScreenTransition(true, notification: notification, context: "willExit")
    }

    @objc private func windowDidExitFullScreen(_ notification: Notification) {
        setFullScreenTransition(false, notification: notification, context: "didExit")
    }

    @objc internal func systemAppearanceDidChange(_ notification: Notification) {
        // R60 Q-F05: Always refresh the cached macOS interface style even while a session override
        // (Light/Dark) is active so cycling back to System reflects desktop theme changes cleanly.
        appearancePreferences.refreshSystemInterfaceStyleAsync { [weak self] _ in
            guard let self, self.effectiveAppearanceMode == .system else { return }
            self.applySelectedAppearanceToView()
            if let hook = self.systemAppearanceReappliedThemeForTesting {
                hook(self.currentThemeString())
            } else {
                self.applyThemeToWebView()
            }
            self.updateThemeButtonState()
            os_log("🌓 [systemAppearance] Applied global macOS appearance", log: self.logger, type: .default)
        }
    }

    @objc private func systemInterfaceStyleDidChange(_ notification: Notification) {
        // R60 Q-F05: Apply late authoritative system-style completions (e.g. after the 750 ms
        // watchdog) to System-mode views without disturbing any explicit Light/Dark override.
        guard effectiveAppearanceMode == .system else { return }
        if isViewLoaded {
            applySelectedAppearanceToView()
        }
        if let hook = systemAppearanceReappliedThemeForTesting {
            hook(currentThemeString())
        } else if isWebViewLoaded {
            applyThemeToWebView()
        }
        updateThemeButtonState()
    }

    private func setFullScreenTransition(
        _ inProgress: Bool,
        notification: Notification,
        context: String
    ) {
        guard let window = notification.object as? NSWindow, window == view.window else {
            return
        }
        let windowID = ObjectIdentifier(window)
        if inProgress {
            fullScreenTransitionWindowID = windowID
        } else if fullScreenTransitionWindowID == windowID {
            fullScreenTransitionWindowID = nil
        }
        sawLiveResizeStartForWindow = nil
        os_log("📊 [fullScreen] %{public}@ inProgress=%{public}@", log: logger, type: .default,
               context, inProgress ? "YES" : "NO")
    }

    #if DEBUG
    @objc private func windowDidChangeScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == self.view.window else {
            return
        }
        os_log("📊 [windowDidChangeScreen] Window changed screen", log: logger, type: .default)
        logScreenEnvironment(context: "windowDidChangeScreen")
    }

    @objc private func windowDidChangeBackingProperties(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window == self.view.window else {
            return
        }
        os_log("📊 [windowDidChangeBackingProperties] Window backing properties changed", log: logger, type: .default)
        logScreenEnvironment(context: "windowDidChangeBackingProperties")
    }

    @objc private func applicationDidChangeScreenParameters(_ notification: Notification) {
        os_log("📊 [applicationDidChangeScreenParameters] App-wide screen parameters changed", log: logger, type: .default)
        logScreenEnvironment(context: "applicationDidChangeScreenParameters")
    }
    #endif
    
    private func constrainSizeToScreen(_ size: CGSize, screen: NSScreen?) -> CGSize {
        QuickLookWindowSizing.constrainSizeToScreen(size, screen: screen, logger: logger)
    }
    
    private func getTargetScreen() -> NSScreen? {
        if let windowScreen = self.view.window?.screen {
            return windowScreen
        }
        
        return NSScreen.main ?? NSScreen.screens.first
    }
    
    private func startFileMonitoring() {
        guard currentURL != nil else { return }

        stopFileMonitoring()

        startPollingTimer()
    }
    
    private func stopFileMonitoring() {
        stopPollingTimer()
    }

    private func startPollingTimer() {
        stopPollingTimer()
        pollingTimer = Timer.scheduledTimer(
            withTimeInterval: followState.interval,
            repeats: true
        ) { [weak self] _ in
            self?.pollFileForChanges()
        }
    }

    private func stopPollingTimer() {
        pollingTimer?.invalidate()
        pollingTimer = nil
    }

    private func handleFollowStatusProbeFailure(in session: UUID, capturedDocGen: Int, url: URL?, error: Error?) {
        guard self.documentGeneration == capturedDocGen,
              self.currentURL == url,
              self.followState.enabled,
              self.followState.session == session else { return }
        guard self.followState.recordStatusProbeFailure(in: session) else { return }
        // Suspend live Follow after repeated consecutive status probe failures while preserving
        // the current selection, displayed tail preview, and stage-specific Follow recovery notice (Q16-10, Q18-09, Q20-04).
        self.followSuspendedByStatusProbeFailure = true
        self.pendingFollowStatusNoticeResolution = false
        self.stopFollowingInternal(preserveStatusProbeSuspension: true)
        let incident = self.errorRegistry.nativeFailure(.renderer, error: error, stage: "follow-status")
        let canRestartFollow = self.followEligible
        let recoveryTitle = canRestartFollow ? "Follow Changes" : "Reload"
        weak var mountedNotice: IncidentNotice?
        mountedNotice = IncidentNotice.attach(
            to: self.view,
            incident: incident,
            recoveryTitle: recoveryTitle,
            recovery: { [weak self] in
                guard let self else { return }
                mountedNotice?.removeFromSuperview()
                if self.followEligible {
                    self.startOrResumeFollowingFromRecovery()
                } else {
                    self.reloadFileManually()
                }
            },
            dismissesOnRecovery: false
        )
    }

    /// QS-11: Schedules a throttled off-main shared-preference refresh independent of content reads
    /// so paused Follow previews still pick up UI language and appearance updates in toolbar/notice
    /// labels without committing waiting tail lines or disturbing active text selections.
    private func refreshSharedPreferencesIfDue() {
        let minInterval = preferencePollMinIntervalForTesting ?? 2.0
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastAsyncPreferencePollUptime >= minInterval else { return }
        lastAsyncPreferencePollUptime = now
        let capturedDocGen = documentGeneration
        _ = appearancePreferences.observePreferenceChangesNonBlockingWithRevision(timeout: 1.0) { [weak self] refreshedSnap, refreshedRev in
            guard let self, self.documentGeneration == capturedDocGen else { return }
            let isPausedOrWaitingFollow = self.followState.enabled && (self.followState.paused || self.followState.linesWaiting)
            if isPausedOrWaitingFollow {
                // Apply native toolbar/notice labels & theme immediately without disrupting paused
                // Follow content, scroll position, or selection.
                self.reconcileNativePreferenceLabelsIfNeeded(from: refreshedSnap, revision: refreshedRev)
                self.latestRefreshedPreferencesForDoc = (docGen: capturedDocGen, revision: refreshedRev, prefs: refreshedSnap)
                return
            }
            self.reconcileRefreshedPreferences(refreshedSnap, revision: refreshedRev, forDocGen: capturedDocGen)
        }
    }

    private func pollFileForChanges() {
        // Defer routine poll ticks while an unstable resample owns the active reload (Q19-07).
        guard !isRenderBusy, activeFollowStatusPollToken == nil, pendingUnstableResampleWorkItem == nil else { return }
        refreshSharedPreferencesIfDue()
        if reconcileCachedPreferencesIfNeeded() { return }
        if followState.enabled {
            // Defer Follow status polling until this WebView has completed its `rendererReady`
            // handshake (`isWebViewLoaded == true`) so an initializing WebView never triggers
            // false 3-strike suspension (Q23-07).
            guard isWebViewLoaded, let activeWebView = webView else { return }
            followStatusPollToken &+= 1
            let pollToken = followStatusPollToken
            activeFollowStatusPollToken = pollToken
            let url = currentURL
            let session = followState.session
            let capturedDocGen = documentGeneration
            followStatusPollTimeoutWorkItem?.cancel()
            let timeoutSeconds = followStatusPollTimeoutForTesting ?? followStatusPollTimeoutInterval
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self, self.activeFollowStatusPollToken == pollToken else { return }
                self.followStatusPollTimeoutWorkItem = nil
                self.activeFollowStatusPollToken = nil
                self.followStatusPollToken &+= 1
                let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                self.handleFollowStatusProbeFailure(in: session, capturedDocGen: capturedDocGen, url: url, error: timeoutErr)
            }
            followStatusPollTimeoutWorkItem = timeoutItem
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

            let handleStatusReply: (Any?, Error?) -> Void = { [weak self, weak activeWebView] result, error in
                guard let self else { return }
                // Clear ownership ONLY from the matching active poll completion (Q12-05).
                guard self.activeFollowStatusPollToken == pollToken else { return }
                self.followStatusPollTimeoutWorkItem?.cancel()
                self.followStatusPollTimeoutWorkItem = nil
                self.activeFollowStatusPollToken = nil
                guard let activeWebView, self.webView === activeWebView,
                      self.documentGeneration == capturedDocGen,
                      self.currentURL == url, self.followState.enabled,
                      self.followState.session == session else { return }
                // Before any preview has rendered while the first Follow tail read is still in flight,
                // an absent Follow controller (`nil`/`NSNull`) must not count toward suspension; keep
                // strict decoding for all non-nil replies so malformed payloads still trip 3 strikes (Q24-02).
                if !self.hasCommittedUsableRenderForCurrentDocument
                    && self.isFileReadInFlight
                    && error == nil
                    && (result == nil || result is NSNull) {
                    return
                }
                // Strictly decode Follow status with typed booleans so malformed payloads (e.g. string
                // "true" or NSNull for `selected`/`copying`) never admit a destructive refresh or reset
                // consecutive failure tracking (Q13-09, Q16-10, Q22-13).
                guard error == nil,
                      let status = QuickLookFollowStatus.decode(result, requirePaused: true) else {
                    self.handleFollowStatusProbeFailure(in: session, capturedDocGen: capturedDocGen, url: url, error: error)
                    return
                }
                // Q35-01: Reconcile JS `active` status with Swift's `followState.enabled` so an
                // inactive renderer FollowFile never leaves the toolbar stuck on "Stop Following"
                // while every subsequent append cancels with `followInactive`.
                if status.active == false {
                    guard self.hasCommittedUsableRenderForCurrentDocument else { return }
                    let resyncScript = "window.setQuickLookFollow && window.setQuickLookFollow(true);"
                    if let runner = self.evalScriptRunnerForTesting {
                        runner(resyncScript) { _, _ in }
                    } else {
                        activeWebView.evaluateJavaScript(resyncScript, completionHandler: nil)
                    }
                    let inactiveErr = NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
                    self.handleFollowStatusProbeFailure(in: session, capturedDocGen: capturedDocGen, url: url, error: inactiveErr)
                    return
                }
                self.followState.statusProbeSucceeded()
                self.followState.paused = status.paused
                self.updateFollowButton()
                // Recheck pending unstable-resample ownership and busy state at callback delivery so
                // a delayed status reply can never cancel an owned manual reload retry (Q20-05),
                // while still allowing the lightweight paused waiting-lines probe when paused (Q12-05).
                guard self.pendingUnstableResampleWorkItem == nil, !self.isRenderBusy else { return }
                if !status.paused && !status.hasSelectionOrCopy {
                    guard !self.isFileReadInFlight else { return }
                    self.reloadFromDisk(onlyIfChanged: true)
                } else { self.checkForWaitingLines() }
            }
            let statusScript = "window.quickLookFollowStatus && window.quickLookFollowStatus();"
            if let runner = evalScriptRunnerForTesting {
                runner(statusScript, handleStatusReply)
            } else {
                activeWebView.evaluateJavaScript(statusScript, completionHandler: handleStatusReply)
            }
        } else if followSuspendedByStatusProbeFailure {
            // Q30-05: Live Follow was suspended by status probe failure — pause ALL automatic
            // refreshes consistently (for both zero and nonzero window offsets) until explicit
            // user recovery or document change (Q20-04).
            return
        } else if hasUnresolvedReloadContentFailure && !lastReloadFailureOriginatedFromTail && reloadContentRecoveryRetryRemaining > 0 {
            // R41 F-08: Consume the single recovery retry only when a physical content read
            // actually starts (after backoff and slot-capacity guards inside reloadFromDisk).
            reloadFromDisk(onlyIfChanged: false, isAutomaticRecoveryRetry: true)
        } else { reloadFromDisk(onlyIfChanged: true) }
    }

    private var pendingUnstableResampleToken: UInt64 = 0
    private var pendingUnstableResampleWorkItem: DispatchWorkItem?
    private var pendingUnstableResampleCompletion: ((QuickLookReloadOutcome) -> Void)?
    internal weak var lastScheduledUnstableResampleWorkItemForTesting: DispatchWorkItem?
    internal var unstableResampleDelayForTesting: TimeInterval?
    private static let maxUnstableTailResampleAttempts = 2

    private func reloadFromDisk(force: Bool = false, onlyIfChanged: Bool = false, isAutomaticRecoveryRetry: Bool = false, unstableResampleAttempt: Int = 0, selectionCheckedForSuppression: Bool = false, skipSuppressedRevision: PreviewFileRevision? = nil, completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        guard let url = currentURL else { completion?(.failed); return }
        if !force && !isAutomaticRecoveryRetry && pendingUnstableResampleWorkItem != nil {
            // Never let an ordinary background poll cancel an owned pending resample retry (Q20-05).
            completion?(.cancelled)
            return
        }
        if force && !isAutomaticRecoveryRetry {
            cancelPendingUnstableResample()
            cancelSuppressionSelectionProbe()
            followSuspendedByStatusProbeFailure = false
            pendingFollowStatusNoticeResolution = true
            dismissedDeferredRevision = nil
            dismissedDeferredPreferenceRevision = nil
            suppressedDeferredPreferenceRevision = nil
        }
        if initialPreparationInFlight {
            if force, let completion {
                pendingReloadCompletionsAfterPrepare.append(completion)
            } else {
                completion?(.cancelled)
            }
            return
        }
        if force {
            reloadStallBackoffUntilUptime = nil
            // Refresh shared preference snapshot off-main without blocking UI/read scheduling
            // while preserving any session-local theme override (S5-32, Q13-18, Q23-05, Q26-01).
            let capturedDocGenForPrefs = documentGeneration
            let (observedPrefs, observedPrefRev) = appearancePreferences.observePreferenceChangesNonBlockingWithRevision { [weak self] refreshedPrefs, refreshedRev in
                self?.reconcileRefreshedPreferences(refreshedPrefs, revision: refreshedRev, forDocGen: capturedDocGenForPrefs)
            }
            lastReconciledNativePreferenceRevision = max(lastReconciledNativePreferenceRevision, observedPrefRev)
            LocalizationManager.apply(languageCode: AppearancePreference.validatedUILanguage(observedPrefs["uiLanguage"] as? String))
            if isViewLoaded {
                applySelectedAppearanceToView()
                refreshLocalizedToolbarLabels()
                if isWebViewLoaded {
                    applyThemeToWebView()
                }
            }
        }
        if force && rendererNeedsReload && isViewLoaded {
            // Preserve the current document's reading zoom across WebContent termination rebuild (S5-07).
            if let existingZoom = webView?.readingZoom {
                pendingZoomToApplyAfterHandshake = existingZoom
            }
            cleanupWebView()
            // Rotate renderer error scope & copy sequence on same-file WebView rebuild while
            // preserving the document delivery epoch so in-flight feedback failures remain deliverable (Q17-03).
            let freshScope = errorRegistry.rotateScopeForSameDocument()
            activeCopyGeneration = freshScope
            rendererNeedsReload = false
            configureWebViewIfNeeded()
        }
        if isFileReadInFlight {
            if force {
                // R43 F-04: Bind queued forced reload intent & completions directly to the active
                // read owner so retiring a Follow tail read never leaks onto a subsequent read.
                if let owner = activeReloadReadOwner {
                    owner.queueForcedReload(completion: completion)
                    owner.cancellation.cancel()
                } else {
                    completion?(.cancelled)
                }
            } else {
                completion?(.cancelled)
            }
            return
        }
        if !force, let backoffUntilUptime = reloadStallBackoffUntilUptime, currentMonotonicUptime() < backoffUntilUptime {
            completion?(.cancelled)
            return
        }
        if isRenderBusy && !force {
            completion?(.cancelled)
            return
        }
        // R45 F-03, R46 F-05 & R46 F-06: When a disk OR preference-only revision is currently
        // suppressed because text was selected, run ONE coalesced, bounded selection-status probe
        // BEFORE acquiring a physical read slot so unchanged polls never stack JS evaluations,
        // stalled renderers still check disk for newer saves via the conservative selection-active
        // path on timeout, and clearing selection retries suppressed preference-only changes once.
        let activeSuppressedDiskRev = (dismissedDeferredRevision == nil) ? suppressedDeferredRevision : nil
        let activeSuppressedPrefRev = (dismissedDeferredPreferenceRevision == nil) ? suppressedDeferredPreferenceRevision : nil
        if !force, onlyIfChanged, !selectionCheckedForSuppression,
           (activeSuppressedDiskRev != nil || activeSuppressedPrefRev != nil),
           let currentWebView = webView,
           !currentWebView.isHidden,
           (asyncScriptRunnerForTesting == nil || evalScriptRunnerForTesting != nil) {
            if activeSuppressionSelectionProbeToken != nil,
               activeSuppressionSelectionProbeWebView === currentWebView {
                completion?(.cancelled)
                return
            }
            let capturedDocGen = documentGeneration
            suppressionSelectionProbeToken &+= 1
            let probeToken = suppressionSelectionProbeToken
            activeSuppressionSelectionProbeToken = probeToken
            activeSuppressionSelectionProbeWebView = currentWebView
            let probeTimeoutSeconds = selectionProbeTimeoutForTesting
                ?? min(3.0, max(0.05, renderTimeoutIntervalForTesting ?? renderTimeoutInterval))
            let probeScript = "(function(){ return typeof window.quickLookFollowStatus === 'function' ? window.quickLookFollowStatus() : null; })();"
            var settled = false
            let proceedAfterSelectionProbe: (Bool) -> Void = { [weak self, weak currentWebView] selectionStillActive in
                guard !settled else { return }
                settled = true
                guard let self else {
                    completion?(.cancelled)
                    return
                }
                guard self.activeSuppressionSelectionProbeToken == probeToken else {
                    completion?(.cancelled)
                    return
                }
                self.suppressionSelectionProbeTimeoutWorkItem?.cancel()
                self.suppressionSelectionProbeTimeoutWorkItem = nil
                self.activeSuppressionSelectionProbeToken = nil
                self.activeSuppressionSelectionProbeWebView = nil
                guard let currentWebView, self.webView === currentWebView,
                      self.documentGeneration == capturedDocGen,
                      self.currentURL == url else {
                    completion?(.cancelled)
                    return
                }
                if !selectionStillActive {
                    if let activeSuppressedDiskRev, self.suppressedDeferredRevision == activeSuppressedDiskRev {
                        self.suppressedDeferredRevision = nil
                        self.suppressedDeferredBaselineRevision = nil
                    }
                    if let activeSuppressedPrefRev,
                       self.suppressedDeferredPreferenceRevision == activeSuppressedPrefRev,
                       self.dismissedDeferredPreferenceRevision == nil {
                        self.suppressedDeferredPreferenceRevision = nil
                        if activeSuppressedDiskRev == nil {
                            let (cachedSnap, cachedRev) = self.appearancePreferences.cachedSharedSnapshotWithRevision()
                            self.reconcileRefreshedPreferences(
                                cachedSnap,
                                revision: cachedRev,
                                forDocGen: capturedDocGen,
                                allowRetryAtCurrentRevision: true
                            )
                            if self.isRenderBusy {
                                completion?(.succeeded)
                                return
                            }
                        }
                    }
                }
                self.reloadFromDisk(
                    force: force,
                    onlyIfChanged: onlyIfChanged,
                    isAutomaticRecoveryRetry: isAutomaticRecoveryRetry,
                    unstableResampleAttempt: unstableResampleAttempt,
                    selectionCheckedForSuppression: true,
                    skipSuppressedRevision: selectionStillActive ? activeSuppressedDiskRev : nil,
                    completion: completion
                )
            }
            let timeoutItem = DispatchWorkItem {
                // R46 F-06: On probe timeout fall back conservatively to selection-active so
                // newer saves on disk are detected immediately while skipping suppressed B.
                proceedAfterSelectionProbe(true)
            }
            suppressionSelectionProbeTimeoutWorkItem?.cancel()
            suppressionSelectionProbeTimeoutWorkItem = timeoutItem
            DispatchQueue.main.asyncAfter(deadline: .now() + probeTimeoutSeconds, execute: timeoutItem)

            let handleSelectionProbe: (Any?, Error?) -> Void = { value, error in
                if error == nil, let status = QuickLookFollowStatus.decode(value, requirePaused: false) {
                    proceedAfterSelectionProbe(status.hasSelectionOrCopy)
                } else {
                    proceedAfterSelectionProbe(true)
                }
            }
            if let runner = evalScriptRunnerForTesting {
                runner(probeScript, handleSelectionProbe)
            } else {
                currentWebView.evaluateJavaScript(probeScript, completionHandler: handleSelectionProbe)
            }
            return
        }
        let physicalKey = currentDocumentCanonicalPath ?? url.standardizedFileURL.path
        let slotTracker = physicalReloadTracker
        guard let reloadSlotToken = slotTracker.tryAcquireToken(pathKey: physicalKey) else {
            // R58 Q-03: Fail immediately with bounded admission exhaustion when both the stalled
            // quarantine and reserve lane are occupied by timed-out workers.
            if slotTracker.isAdmissionExhausted {
                let exhaustedCompletions = detachRetiringPhysicalReadWaiter()
                if coalescedReloadPendingForPath?.pathKey == physicalKey {
                    coalescedReloadPendingForPath = nil
                }
                let exhaustedErr = NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
                if force || isAutomaticRecoveryRetry {
                    handleRefreshFailure(
                        exhaustedErr,
                        manual: force,
                        fromTail: followState.enabled,
                        isAutomaticRecoveryRetry: isAutomaticRecoveryRetry
                    )
                }
                for cb in exhaustedCompletions { cb(.failed) }
                completion?(.failed)
                return
            }
            // A previous physical reload read for this path (or the bounded global pool) is still
            // blocked inside the filesystem: coalesce instead of spawning another worker (Q14-04),
            // preserving automatic failure-recovery retry intent, Follow session ownership, and
            // unstable-resample attempt count across slot contention (R41 F-08, R42 F-04, R42 F-08).
            let capturedDocGenForWait = documentGeneration
            let capturedURLForWait = url
            let capturedFollowingForWait = followState.enabled
            let capturedFollowSessionForWait = capturedFollowingForWait ? followState.session : nil
            let existing: QueuedPhysicalReloadIntent? = {
                guard let candidate = coalescedReloadPendingForPath,
                      candidate.docGen == capturedDocGenForWait,
                      candidate.url == capturedURLForWait,
                      candidate.pathKey == physicalKey,
                      candidate.following == capturedFollowingForWait,
                      (!capturedFollowingForWait || candidate.followSession == capturedFollowSessionForWait) else {
                    return nil
                }
                return candidate
            }()
            let isFreshUserAction = force && !isAutomaticRecoveryRetry && unstableResampleAttempt == 0
            let mergedForce = force || (existing?.force == true)
            let mergedUnstableAttempt = isFreshUserAction
                ? 0
                : max(unstableResampleAttempt, existing?.unstableResampleAttempt ?? 0)
            let isFailureRecoveryRetry = isAutomaticRecoveryRetry && unstableResampleAttempt == 0
            let mergedAutoRetry = isFreshUserAction
                ? false
                : (mergedUnstableAttempt > 0 || (!mergedForce && (isFailureRecoveryRetry || (existing?.isAutomaticRecoveryRetry == true))))
            let mergedIntent = QueuedPhysicalReloadIntent(
                docGen: capturedDocGenForWait,
                url: capturedURLForWait,
                pathKey: physicalKey,
                force: mergedForce,
                isAutomaticRecoveryRetry: mergedAutoRetry,
                unstableResampleAttempt: mergedUnstableAttempt,
                following: capturedFollowingForWait,
                followSession: capturedFollowSessionForWait
            )
            coalescedReloadPendingForPath = mergedIntent
            if force {
                // Register a bounded, cancellable slot waiter bound to this document, Follow
                // session, and unstable-resample attempt so brief contention from an earlier read
                // waits for capacity instead of immediately failing or resetting attempts (Q20-03, R42 F-08).
                let matchesExistingWaiter = pendingPhysicalSlotWaiterID != nil
                    && pendingPhysicalSlotWaitIntent?.docGen == capturedDocGenForWait
                    && pendingPhysicalSlotWaitIntent?.url == capturedURLForWait
                    && pendingPhysicalSlotWaitIntent?.pathKey == physicalKey
                    && pendingPhysicalSlotWaitIntent?.following == capturedFollowingForWait
                    && pendingPhysicalSlotWaitIntent?.followSession == capturedFollowSessionForWait
                if !matchesExistingWaiter {
                    cancelRetiringPhysicalReadWait(outcome: .cancelled)
                    // Restore mergedIntent after cancelling an unrelated waiter so the new request survives.
                    coalescedReloadPendingForPath = mergedIntent
                } else {
                    pendingPhysicalSlotWaitIntent = mergedIntent
                }
                if let completion {
                    pendingRetiringPhysicalReadCompletions.append(completion)
                }
                if pendingPhysicalSlotWaiterID == nil {
                    let waiterID = UUID()
                    pendingPhysicalSlotWaiterID = waiterID
                    pendingPhysicalSlotWaitTracker = slotTracker
                    pendingPhysicalSlotWaitIntent = mergedIntent
                    let waitTimeout = fileReadTimeoutIntervalForTesting ?? fileReadTimeoutInterval
                    let timeoutWork = DispatchWorkItem { [weak self] in
                        guard let self,
                              self.pendingPhysicalSlotWaiterID == waiterID,
                              self.documentGeneration == capturedDocGenForWait,
                              self.currentURL == capturedURLForWait else {
                            return
                        }
                        // Q29-09: Detach expired waiter and capture completions BEFORE calling
                        // `handleRefreshFailure` (which stops Follow and drains waiters as `.cancelled`),
                        // then settle the detached completions once with `.failed`.
                        let expiredCompletions = self.detachRetiringPhysicalReadWaiter()
                        if self.coalescedReloadPendingForPath?.pathKey == physicalKey {
                            self.coalescedReloadPendingForPath = nil
                        }
                        let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                        self.handleRefreshFailure(timeoutErr, manual: true, fromTail: capturedFollowingForWait)
                        for cb in expiredCompletions { cb(.failed) }
                    }
                    retiringPhysicalReadWaitTimeoutWorkItem = timeoutWork
                    DispatchQueue.main.asyncAfter(deadline: .now() + waitTimeout, execute: timeoutWork)
                    slotTracker.addCapacityWaiter(id: waiterID, pathKey: physicalKey) { [weak self] in
                        guard let self,
                              self.pendingPhysicalSlotWaiterID == waiterID else { return }
                        let wokeIntent = self.pendingPhysicalSlotWaitIntent ?? mergedIntent
                        self.retiringPhysicalReadWaitTimeoutWorkItem?.cancel()
                        self.retiringPhysicalReadWaitTimeoutWorkItem = nil
                        self.pendingPhysicalSlotWaiterID = nil
                        self.pendingPhysicalSlotWaitTracker = nil
                        self.pendingPhysicalSlotWaitIntent = nil
                        let queuedCompletions = self.pendingRetiringPhysicalReadCompletions
                        self.pendingRetiringPhysicalReadCompletions.removeAll()
                        guard self.documentGeneration == capturedDocGenForWait,
                              self.currentURL == capturedURLForWait,
                              !self.followSuspendedByStatusProbeFailure,
                              self.followState.enabled == capturedFollowingForWait,
                              (!capturedFollowingForWait || self.followState.session == capturedFollowSessionForWait) else {
                            if self.coalescedReloadPendingForPath?.pathKey == physicalKey {
                                self.coalescedReloadPendingForPath = nil
                            }
                            for cb in queuedCompletions { cb(.cancelled) }
                            return
                        }
                        if self.coalescedReloadPendingForPath?.pathKey == physicalKey {
                            self.coalescedReloadPendingForPath = nil
                        }
                        self.reloadStallBackoffUntilUptime = nil
                        let combined: ((QuickLookReloadOutcome) -> Void)? = queuedCompletions.isEmpty ? nil : { outcome in
                            for cb in queuedCompletions { cb(outcome) }
                        }
                        self.reloadFromDisk(
                            force: wokeIntent.force,
                            onlyIfChanged: false,
                            isAutomaticRecoveryRetry: wokeIntent.isAutomaticRecoveryRetry,
                            unstableResampleAttempt: wokeIntent.unstableResampleAttempt,
                            completion: combined
                        )
                    }
                }
            } else {
                completion?(.cancelled)
            }
            return
        }
        if isAutomaticRecoveryRetry && unstableResampleAttempt == 0 {
            guard hasUnresolvedReloadContentFailure
                    && !lastReloadFailureOriginatedFromTail
                    && reloadContentRecoveryRetryRemaining > 0 else {
                slotTracker.release(reloadSlotToken)
                completion?(.cancelled)
                return
            }
            reloadContentRecoveryRetryRemaining -= 1
        }
        let version = fileReadVersion.next()
        let capturedDocGen = documentGeneration
        let following = followState.enabled
        let capturedFollowSession = following ? followState.session : nil
        let readOwner = ReloadReadOwner(
            version: version,
            physicalPathKey: physicalKey,
            isFollowTailRead: following,
            followSession: capturedFollowSession,
            physicalSlotToken: reloadSlotToken,
            physicalSlotTracker: slotTracker,
            completion: completion
        )
        activeReloadReadOwner = readOwner
        let readCancel = readOwner.cancellation
        let knownOriginallySymlink = currentURLOriginallySymlink
        let limit = MarkdownPreviewPolicy.readLimit(for: url)
        let previousRevision = !following && showsTailWindow ? nil : previewRevision
        // After exhausting the single automatic retry for an unchanged failed revision in this
        // window, poll only metadata until the revision changes or the user requests Reload (Q16-01).
        // Similarly, if the user explicitly dismissed the `selection-deferred` notice for a specific
        // revision, OR that revision is still suppressed while text remains selected, skip routine
        // unchanged polls for that revision until selection clears, a newer edit arrives on disk,
        // or the user clicks Reload (Q26-15, Q27-02, R45 F-03).
        let effectiveSuppressedRev = skipSuppressedRevision ?? (selectionCheckedForSuppression ? nil : suppressedDeferredRevision)
        let skipUnchangedFailedRev: PreviewFileRevision? = (!force && onlyIfChanged && failedContentRevision != nil && reloadContentRecoveryRetryRemaining == 0 && failedContentOriginatedFromTail == following)
            ? failedContentRevision
            : ((!force && onlyIfChanged) ? (dismissedDeferredRevision ?? effectiveSuppressedRev) : nil)
        let previousTailSnapshot = following ? lastTailSnapshot : nil
        let reloadReader = reloadFileReaderForTesting
        let onProductionReadAttempt = onProductionContentReadAttemptForTesting
        let metadataLookup = metadataLookupForTesting
        // Arm a cancellable deadline on the one-shot read owner so a stalled mount cannot wedge
        // polling AND a late background read can never invoke completion a second time (Q12-04, Q13-14, Q14-04).
        let readTimeout = fileReadTimeoutIntervalForTesting ?? fileReadTimeoutInterval
        readOwner.armTimeout(after: readTimeout) { [weak self, weak readOwner] in
            guard let self, let readOwner,
                  self.activeReloadReadOwner === readOwner,
                  !readOwner.isSettled,
                  self.documentGeneration == capturedDocGen,
                  self.currentURL == url else { return }
            self.activeReloadReadOwner = nil
            // R53 Q-06: Retire the timed-out physical reload slot into stalled quarantine so
            // unrelated healthy documents are never starved while the hung volume recovers.
            slotTracker.markTimedOut(reloadSlotToken)
            readOwner.cancellation.cancel()
            _ = self.fileReadVersion.next()
            self.consecutiveReloadTimeouts = min(self.consecutiveReloadTimeouts + 1, 6)
            let backoffBase = min(readTimeout, 2.0)
            let backoffDelay = min(30.0, backoffBase * pow(2.0, Double(self.consecutiveReloadTimeouts - 1)))
            self.reloadStallBackoffUntilUptime = self.currentMonotonicUptime() + backoffDelay
            let timeoutErr = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
            let queuedForced = readOwner.takeQueuedForcedReload()
            if queuedForced.requested || !queuedForced.completions.isEmpty {
                let coalescedForced = queuedForced.completions
                readOwner.settle(.cancelled)
                self.reloadFromDisk(force: true) { outcome in
                    for cb in coalescedForced { cb(outcome) }
                }
                return
            }
            if self.pendingSearchRequest, case .unstable = self.previewFileSizeState {
                self.pendingSearchRequest = false
                self.pendingSearchRequestBoundToDocument = false
                self.showFailure(.search)
            }
            self.handleRefreshFailure(timeoutErr, manual: force, fromTail: following, isAutomaticRecoveryRetry: isAutomaticRecoveryRetry)
            if self.needsInitialRenderForCurrentDocument,
               !self.hasCommittedUsableRenderForCurrentDocument,
               self.pendingMarkdown != nil,
               self.isWebViewLoaded {
                self.renderCurrentMode(force: true)
            }
            readOwner.settle(.failed)
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var refreshedCanonicalPath: String?
            var refreshedCanonicalBaseDirectory: URL?
            var parentDirectoryChangedDuringRead = false
            var openedRevision: PreviewFileRevision?
            let result = Result<PreviewFileReader.Snapshot?, Error> {
                if readCancel.isCancelled { throw CocoaError(.userCancelled) }
                let rejectSymlink = self?.resolveRejectSymlinkOffMain(
                    knownOriginallySymlink: knownOriginallySymlink,
                    url: url,
                    capturedDocGen: capturedDocGen,
                    metadataLookup: metadataLookup
                ) ?? !(knownOriginallySymlink ?? false)
                if readCancel.isCancelled { throw CocoaError(.userCancelled) }
                let isLeafSymlink = !rejectSymlink
                let parentDirURL = url.deletingLastPathComponent()
                let preReadParentIdentity = isLeafSymlink ? BoundedFileReader.revision(at: parentDirURL)?.identity : nil
                let preReadParentCanonical = isLeafSymlink ? parentDirURL.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL : nil
                let snap: PreviewFileReader.Snapshot?
                if let reloadReader {
                    let effectivePrevRev = skipUnchangedFailedRev ?? previousRevision
                    snap = try reloadReader(url, limit, onlyIfChanged, effectivePrevRev, previousTailSnapshot, following, rejectSymlink, { readCancel.isCancelled })
                } else {
                    if onlyIfChanged {
                        let currentRev = try PreviewFileReader.revision(at: url, rejectSymlink: rejectSymlink)
                        if currentRev == previousRevision || (skipUnchangedFailedRev != nil && currentRev == skipUnchangedFailedRev) {
                            return nil
                        }
                    }
                    onProductionReadAttempt?()
                    snap = following
                        ? try PreviewFileReader.readTail(url, window: limit, previous: previousTailSnapshot, rejectSymlink: rejectSymlink, shouldCancel: { readCancel.isCancelled }, onRevisionOpened: { openedRevision = $0 })
                        : try PreviewFileReader.read(url, limit: limit, rejectSymlink: rejectSymlink, shouldCancel: { readCancel.isCancelled }, onRevisionOpened: { openedRevision = $0 })
                }
                if let snap {
                    // R42 F-01 & R43 F-05: Prefer descriptor-bound canonical path (`F_GETPATH`)
                    // and bind the companion image base directory to the exact same read.
                    let resolvedPath = snap.canonicalPath ?? metadataLookup?(url).canonicalPath ?? ReadingJourneyStore.path(url)
                    refreshedCanonicalPath = resolvedPath
                    if isLeafSymlink {
                        let postReadParentIdentity = BoundedFileReader.revision(at: parentDirURL)?.identity
                        if preReadParentIdentity != postReadParentIdentity {
                            parentDirectoryChangedDuringRead = true
                        }
                        refreshedCanonicalBaseDirectory = preReadParentCanonical
                    } else {
                        refreshedCanonicalBaseDirectory = URL(fileURLWithPath: resolvedPath)
                            .deletingLastPathComponent()
                            .standardizedFileURL
                    }
                }
                return snap
            }
            // Release physical concurrency slot strictly AFTER the blocking filesystem call has
            // actually returned (independent of any earlier UI timeout) (Q14-04).
            // Never synthesize `openedRevision` via a post-failure path lookup when `open` failed,
            // so a replacement file appearing after ENOENT is never marked failed unread (Q19-01).
            slotTracker.release(reloadSlotToken)
            DispatchQueue.main.async {
                guard let self else {
                    readOwner.settle(.cancelled)
                    return
                }
                let wasRetiringOwnedSlot = self.retiringPhysicalReadPathKeys.removeValue(forKey: ObjectIdentifier(readOwner)) != nil
                let isCurrentDoc = self.documentGeneration == capturedDocGen && self.currentURL == url
                let ownsActiveRead = self.activeReloadReadOwner === readOwner
                if ownsActiveRead {
                    self.activeReloadReadOwner = nil
                    readOwner.cancelTimeout()
                }
                // Validate document generation, active ownership, one-shot status, AND read version BEFORE
                // consuming a result or queued forced reloads so timed-out/retired reads never double-settle (S2-07, Q13-14).
                guard isCurrentDoc, ownsActiveRead, !readOwner.isSettled, self.fileReadVersion.isCurrent(version) else {
                    readOwner.settle(.cancelled)
                    // If a stalled or retiring physical read just returned and a coalesced
                    // transition/retry was queued for the same current document, trigger ONE clean
                    // successor read ONLY if its owning Follow session and suspension state remain
                    // valid, preserving its unstable-resample attempt count (Q14-04, R42 F-04, R42 F-08).
                    if isCurrentDoc,
                       let pending = self.coalescedReloadPendingForPath,
                       pending.docGen == capturedDocGen,
                       pending.url == url,
                       pending.pathKey == physicalKey,
                       !self.isFileReadInFlight {
                        self.coalescedReloadPendingForPath = nil
                        let waiterMatches = self.pendingPhysicalSlotWaitIntent?.docGen == capturedDocGen
                            && self.pendingPhysicalSlotWaitIntent?.url == url
                            && self.pendingPhysicalSlotWaitIntent?.pathKey == physicalKey
                        if waiterMatches {
                            if let waiterID = self.pendingPhysicalSlotWaiterID {
                                self.pendingPhysicalSlotWaitTracker?.removeCapacityWaiter(id: waiterID)
                            }
                            self.pendingPhysicalSlotWaiterID = nil
                            self.pendingPhysicalSlotWaitTracker = nil
                            self.pendingPhysicalSlotWaitIntent = nil
                            self.retiringPhysicalReadWaitTimeoutWorkItem?.cancel()
                            self.retiringPhysicalReadWaitTimeoutWorkItem = nil
                        }
                        let queuedCompletions = waiterMatches ? self.pendingRetiringPhysicalReadCompletions : []
                        if waiterMatches {
                            self.pendingRetiringPhysicalReadCompletions.removeAll()
                        }
                        guard !self.followSuspendedByStatusProbeFailure,
                              self.followState.enabled == pending.following,
                              (!pending.following || self.followState.session == pending.followSession) else {
                            for cb in queuedCompletions { cb(.cancelled) }
                            return
                        }
                        self.reloadStallBackoffUntilUptime = nil
                        let combined: ((QuickLookReloadOutcome) -> Void)? = queuedCompletions.isEmpty ? nil : { outcome in
                            for cb in queuedCompletions { cb(outcome) }
                        }
                        let nextOnlyIfChanged = !pending.force && !pending.isAutomaticRecoveryRetry && pending.unstableResampleAttempt == 0
                        self.reloadFromDisk(
                            force: pending.force,
                            onlyIfChanged: nextOnlyIfChanged,
                            isAutomaticRecoveryRetry: pending.isAutomaticRecoveryRetry,
                            unstableResampleAttempt: pending.unstableResampleAttempt,
                            completion: combined
                        )
                    } else if wasRetiringOwnedSlot,
                              !self.retiringPhysicalReadPathKeys.values.contains(physicalKey),
                              let intent = self.pendingPhysicalSlotWaitIntent,
                              intent.docGen == capturedDocGen,
                              intent.url == url,
                              intent.pathKey == physicalKey,
                              !isCurrentDoc {
                        self.cancelRetiringPhysicalReadWait(outcome: .cancelled)
                    }
                    return
                }
                if self.coalescedReloadPendingForPath?.pathKey == physicalKey {
                    self.coalescedReloadPendingForPath = nil
                }
                let queuedForced = readOwner.takeQueuedForcedReload()
                if queuedForced.requested || !queuedForced.completions.isEmpty {
                    let coalescedForced = queuedForced.completions
                    // Supersede this finished/cancelled read with ONE coalesced forced reload.
                    readOwner.settle(.cancelled)
                    self.reloadFromDisk(force: true) { outcome in
                        for cb in coalescedForced { cb(outcome) }
                    }
                    return
                }
                guard self.fileReadVersion.isCurrent(version) else {
                    readOwner.settle(.cancelled)
                    return
                }
                // Bind tail reads to their originating Follow session so stopping or restarting
                // Follow before completion never lets a stale tail window replace compact/head state (Q19-03).
                if following {
                    guard self.followState.enabled, self.followState.session == capturedFollowSession else {
                        readOwner.settle(.cancelled)
                        return
                    }
                    // If the user scrolled up and paused Follow while this automatic tail read was
                    // in flight, preserve the displayed window/revision and mark newer lines waiting (Q24-03).
                    if !force && self.followState.paused {
                        if let snapshot = try? result.get(), snapshot.revision != self.previewRevision {
                            if let session = capturedFollowSession,
                               self.followState.markLinesWaiting(in: session) {
                                self.updateFollowButton()
                                self.webView?.evaluateJavaScript(
                                    "window.quickLookFollowWaiting && window.quickLookFollowWaiting(true);",
                                    completionHandler: nil
                                )
                            }
                        }
                        readOwner.settle(.cancelled)
                        return
                    }
                }
                do {
                    guard let snapshot = try result.get() else {
                        self.consecutiveReloadTimeouts = 0
                        self.reloadStallBackoffUntilUptime = nil
                        // Never let an unchanged metadata poll dismiss an unresolved content-read
                        // failure or tail/Follow failure until an actual content read succeeds or
                        // the user explicitly dismisses the notice (Q11-02, Q12-07, Q12-15, Q14-03).
                        if !self.hasUnresolvedReloadContentFailure {
                            self.followState.succeeded()
                            if self.pollingTimer == nil { self.startFileMonitoring() }
                            if self.hasCommittedUsableRenderForCurrentDocument
                                && self.webView?.isHidden == false
                                && (!self.lastReloadFailureOriginatedFromTail || following) {
                                self.lastReloadFailureOriginatedFromTail = false
                                for notice in self.view.subviews.compactMap({ $0 as? IncidentNotice }) where !notice.isFallbackOverlay && notice.failureKind == .reload {
                                    notice.removeFromSuperview()
                                }
                            }
                        }
                        if (force || self.needsInitialRenderForCurrentDocument),
                           !self.hasCommittedUsableRenderForCurrentDocument,
                           !self.isRenderBusy,
                           self.pendingMarkdown != nil,
                           self.isWebViewLoaded {
                            let handedOffCompletion = readOwner.takeCompletionForHandoff()
                            self.renderCurrentMode(force: force, completion: handedOffCompletion)
                            return
                        }
                        _ = self.reconcileCachedPreferencesIfNeeded()
                        // Q34-02: If Find was waiting on this unchanged/suppressed metadata poll,
                        // settle it immediately so Command-F never stays pending indefinitely.
                        if self.pendingSearchRequest {
                            self.completePendingSearchRequest()
                        }
                        readOwner.settle(.succeeded)
                        return
                    }
                    let compareCanonicalPath = self.hasCommittedUsableRenderForCurrentDocument
                        ? (self.committedDocumentCanonicalPath ?? self.currentDocumentCanonicalPath)
                        : self.currentDocumentCanonicalPath
                    let canonicalPathChanged = refreshedCanonicalPath != nil && refreshedCanonicalPath != compareCanonicalPath
                    let compareCanonicalBase = self.hasCommittedUsableRenderForCurrentDocument
                        ? (self.committedDocumentCanonicalBaseDirectory ?? self.currentDocumentCanonicalBaseDirectory)
                        : self.currentDocumentCanonicalBaseDirectory
                    let canonicalBaseChanged = refreshedCanonicalBaseDirectory != nil && refreshedCanonicalBaseDirectory != compareCanonicalBase
                    if !self.hasCommittedUsableRenderForCurrentDocument {
                        if let refreshedCanonicalPath {
                            self.currentDocumentCanonicalPath = refreshedCanonicalPath
                        }
                        if let refreshedCanonicalBaseDirectory {
                            self.currentDocumentCanonicalBaseDirectory = refreshedCanonicalBaseDirectory
                        }
                    }
                    // If a tail or head read raced with truncation, replacement, or an in-place
                    // rewrite (including a growing rewrite that invalidates the scanned line offset,
                    // Q21-02, or an initial/post-failure reload before any usable render exists, Q22-03),
                    // route through bounded resample instead of publishing a torn snapshot (Q15-05, Q18-01, Q19-02).
                    let isUnstableOverwriteRisk = snapshot.tailTruncatedOrReplaced
                        || parentDirectoryChangedDuringRead
                        || (snapshot.changedDuringRead
                            && (!following || (snapshot.observedPostReadSize ?? snapshot.size) <= snapshot.size))
                    if isUnstableOverwriteRisk {
                        let observedSize = max(snapshot.size, snapshot.observedPostReadSize ?? snapshot.size)
                        self.previewFileSize = max(self.previewFileSize, observedSize)
                        self.previewFileSizeState = .unstable(lastObserved: observedSize)
                        self.previewSizeObservationEpoch &+= 1
                        if unstableResampleAttempt < Self.maxUnstableTailResampleAttempts {
                            let nextAttempt = unstableResampleAttempt + 1
                            let handedOffCompletion = readOwner.takeCompletionForHandoff()
                            self.cancelPendingUnstableResample()
                            self.pendingUnstableResampleCompletion = handedOffCompletion
                            self.pendingUnstableResampleToken &+= 1
                            let resampleToken = self.pendingUnstableResampleToken
                            // Use sequence token instead of self-capturing the DispatchWorkItem (Q19-08).
                            let workItem = DispatchWorkItem { [weak self] in
                                guard let self,
                                      self.pendingUnstableResampleToken == resampleToken else {
                                    return
                                }
                                self.pendingUnstableResampleWorkItem = nil
                                let cb = self.pendingUnstableResampleCompletion
                                self.pendingUnstableResampleCompletion = nil
                                guard self.documentGeneration == capturedDocGen,
                                      self.currentURL == url,
                                      self.followState.enabled == following,
                                      (!following || self.followState.session == capturedFollowSession) else {
                                    cb?(.cancelled)
                                    return
                                }
                                if following && !force && self.followState.paused {
                                    if let session = capturedFollowSession,
                                       self.followState.markLinesWaiting(in: session) {
                                        self.updateFollowButton()
                                        self.webView?.evaluateJavaScript(
                                            "window.quickLookFollowWaiting && window.quickLookFollowWaiting(true);",
                                            completionHandler: nil
                                        )
                                    }
                                    cb?(.cancelled)
                                    return
                                }
                                self.reloadFromDisk(
                                    force: force,
                                    onlyIfChanged: false,
                                    isAutomaticRecoveryRetry: true,
                                    unstableResampleAttempt: nextAttempt,
                                    completion: cb
                                )
                            }
                            self.pendingUnstableResampleWorkItem = workItem
                            self.lastScheduledUnstableResampleWorkItemForTesting = workItem
                            let delay = self.unstableResampleDelayForTesting ?? 0.05
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
                            return
                        }
                        // Exhausted bounded resamples: preserve the last usable preview, stop Follow
                        // with bounded backoff, resolve any search waiting for a stable size, and surface a
                        // single persistent reload incident with recovery and reporting (Q16-03, Q18-01).
                        self.consecutiveReloadTimeouts = min(self.consecutiveReloadTimeouts + 1, 6)
                        let backoffDelay = min(30.0, 2.0 * pow(2.0, Double(self.consecutiveReloadTimeouts - 1)))
                        self.reloadStallBackoffUntilUptime = self.currentMonotonicUptime() + backoffDelay
                        if self.pendingSearchRequest {
                            self.pendingSearchRequest = false
                            self.pendingSearchRequestBoundToDocument = false
                            self.showFailure(.search)
                        }
                        let unstableErr = NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
                        self.handleRefreshFailure(
                            unstableErr,
                            manual: true,
                            fromTail: following,
                            isAutomaticRecoveryRetry: true,
                            isUnstableResampleExhaustion: true,
                            failedRevision: snapshot.revision
                        )
                        readOwner.settle(.failed)
                        return
                    }
                    self.consecutiveReloadTimeouts = 0
                    self.reloadStallBackoffUntilUptime = nil
                    // Retain an unresolved Follow tail error across automatic head reads until a valid
                    // tail is read, the user explicitly chooses Reload/head, or dismisses the notice (Q16-02).
                    let clearsPendingTailFailure = following || force
                    let preserveTailFailureNotice = self.lastReloadFailureOriginatedFromTail && !clearsPendingTailFailure
                    if !preserveTailFailureNotice {
                        self.lastReloadFailureOriginatedFromTail = false
                        self.hasUnresolvedReloadContentFailure = false
                        self.failedContentRevision = nil
                        self.failedContentOriginatedFromTail = false
                        self.reloadContentRecoveryRetryRemaining = 0
                        self.lastPresentedReloadFailureSignature = nil
                        self.suppressedAutoReloadFailureSignature = nil
                        self.followState.succeeded()
                    }
                    if self.pollingTimer == nil { self.startFileMonitoring() }
                    let compareStartByte = self.hasCommittedUsableRenderForCurrentDocument ? self.displayedWindowStartByte : self.windowStartByte
                    let compareOmitsLeadingContent = self.hasCommittedUsableRenderForCurrentDocument ? self.displayedWindowOmitsLeadingContent : self.windowOmitsLeadingContent
                    let compareEndByte = self.hasCommittedUsableRenderForCurrentDocument ? self.displayedWindowEndByte : self.windowEndByte
                    let compareStartLine = self.hasCommittedUsableRenderForCurrentDocument ? self.displayedWindowStartLine : self.windowStartLine
                    let compareStartLineUnknown = self.hasCommittedUsableRenderForCurrentDocument ? self.displayedWindowStartLineUnknown : self.windowStartLineUnknown
                    let compareIncomplete = self.hasCommittedUsableRenderForCurrentDocument ? self.displayedHasIncompleteTrailingSequence : self.windowHasIncompleteTrailingSequence
                    let compareFileSize = self.hasCommittedUsableRenderForCurrentDocument ? self.displayedPreviewFileSize : self.previewFileSize
                    let moved = snapshot.startByte != compareStartByte
                        || snapshot.omitsLeadingContent != compareOmitsLeadingContent
                        || snapshot.startLine != compareStartLine
                        || snapshot.prefixScanBounded != compareStartLineUnknown
                    let incompleteChanged = snapshot.hasIncompleteTrailingSequence != compareIncomplete
                        || snapshot.displayedEndByte != compareEndByte
                    let effectiveObservedSize = max(snapshot.size, snapshot.observedPostReadSize ?? snapshot.size)
                    let sizeChanged = effectiveObservedSize != compareFileSize
                    let limitKindChanged = PreviewLimitNotice.failureKind(fileSize: compareFileSize) != PreviewLimitNotice.failureKind(fileSize: effectiveObservedSize)
                    let revisionChanged = previousRevision != nil && snapshot.revision != previousRevision
                    let previous = self.hasCommittedUsableRenderForCurrentDocument ? (self.lastCommittedPreviewContent ?? self.pendingMarkdown) : self.pendingMarkdown
                    let priorTruncated = self.hasCommittedUsableRenderForCurrentDocument ? self.displayedPreviewIsTruncated : self.previewIsTruncated
                    let needsInitialRender = (self.needsInitialRenderForCurrentDocument || (!self.hasCommittedUsableRenderForCurrentDocument && revisionChanged)) && !self.isRenderBusy
                    let needsRender = force || moved || incompleteChanged || limitKindChanged || canonicalPathChanged || canonicalBaseChanged || needsInitialRender || !Self.contentBytesEqual(snapshot.content, previous) || snapshot.isTruncated != priorTruncated
                    if needsRender {
                        self.pendingRenderCanonicalPath = refreshedCanonicalPath ?? self.currentDocumentCanonicalPath
                        self.pendingRenderCanonicalBaseDirectory = refreshedCanonicalBaseDirectory ?? self.currentDocumentCanonicalBaseDirectory
                    } else {
                        if let refreshedCanonicalPath {
                            self.currentDocumentCanonicalPath = refreshedCanonicalPath
                            self.committedDocumentCanonicalPath = refreshedCanonicalPath
                            self.pendingRenderCanonicalPath = nil
                        }
                        if let refreshedCanonicalBaseDirectory {
                            self.currentDocumentCanonicalBaseDirectory = refreshedCanonicalBaseDirectory
                            self.committedDocumentCanonicalBaseDirectory = refreshedCanonicalBaseDirectory
                            self.pendingRenderCanonicalBaseDirectory = nil
                        }
                    }
                    // Keep currently displayed preview's truncation warning & notices intact until
                    // the replacement render actually commits so a failed replacement never strips
                    // the limit warning from a still-visible truncated document (Q22-23).
                    let deferDisplayedWindowUntilCommit = needsRender && self.hasCommittedUsableRenderForCurrentDocument
                    for notice in self.view.subviews.compactMap({ $0 as? IncidentNotice })
                        // Following shows the end, so the incomplete-preview panel goes until Follow is off.
                        // Preserve any active feedback fallback overlay and unresolved Finder / host-open
                        // / size-preflight / diagram-export recovery notices until resolved or dismissed (Q10-04, Q29-11, Q31-06, Q34-06).
                        where !notice.isFallbackOverlay
                            && notice.noticeGroupKey != "diagram-export"
                            && !Self.preservedHandoffNoticeStages.contains(notice.incidentForTesting.stage ?? "")
                            && (((!preserveTailFailureNotice && notice.failureKind == .reload) || notice.failureKind == .fileRead) || (!deferDisplayedWindowUntilCommit && [.previewLimit, .previewLimitBeyondApp].contains(notice.failureKind) && !snapshot.isTruncated)) {
                        notice.removeFromSuperview()
                    }
                    let preApplyRevision = self.previewRevision
                    let preApplyTailSnapshot = self.lastTailSnapshot
                    let preApplyPendingMarkdown = self.pendingMarkdown
                    if moved && !following { self.scrollToTopAfterRender = true }
                    self.applyWindow(snapshot, limit: limit, publishDisplayedImmediately: !deferDisplayedWindowUntilCommit)
                    if self.pendingSearchRequest {
                        self.completePendingSearchRequest()
                    }
                    // Q31-07: Only clear image-failure state immediately when no committed page stays
                    // displayed; while a replacement is deferred (e.g. text selected), preserve the
                    // visible page's queued image warning until the replacement actually commits.
                    if needsRender && !deferDisplayedWindowUntilCommit {
                        self.previewHasUnreadableImages = false
                        self.pendingDeferredImageIncident = nil
                    }
                    if !deferDisplayedWindowUntilCommit && (needsRender || sizeChanged) {
                        let presentIncident = force || limitKindChanged || snapshot.isTruncated != priorTruncated
                        self.updateTruncationNotice(snapshot.isTruncated, presentIncident: presentIncident)
                    }
                    if needsRender {
                        self.prevMarkdown = moved ? nil : previous
                        self.pendingMarkdown = snapshot.content
                        let handedOffCompletion = readOwner.takeCompletionForHandoff()
                        let isAutoFollowTail = following && !force
                        if self.isWebViewLoaded {
                            let queuedHandshake = self.pendingHandshakeReloadCompletions
                            self.pendingHandshakeReloadCompletions.removeAll()
                            let combinedCompletion: ((QuickLookReloadOutcome) -> Void)? = (handedOffCompletion != nil || !queuedHandshake.isEmpty) ? { outcome in
                                handedOffCompletion?(outcome)
                                for cb in queuedHandshake { cb(outcome) }
                            } : nil
                            // Only hand off a suffix after comparing the actual bytes in both windows.
                            if following, !force, !moved, let previous,
                               snapshot.content.utf8.count > previous.utf8.count,
                               snapshot.content.utf8.starts(with: previous.utf8) {
                                let added = String(decoding: snapshot.content.utf8.dropFirst(previous.utf8.count), as: UTF8.self)
                                self.renderPendingMarkdown(
                                    appending: added,
                                    toLength: previous.utf16.count,
                                    isAutomaticFollowTail: true,
                                    followSession: capturedFollowSession,
                                    previousRevisionForPauseRestore: preApplyRevision,
                                    previousTailSnapshotForPauseRestore: preApplyTailSnapshot,
                                    previousPendingContentForPauseRestore: preApplyPendingMarkdown,
                                    completion: combinedCompletion
                                )
                            } else if following && self.currentViewMode == .preview {
                                // Propagate Follow session ownership on BOTH forced Start/Resume and
                                // automatic tail renders while keeping pause/selection override policy
                                // separated via `isAutomaticFollowTail` (Q28-03).
                                self.renderPendingMarkdown(
                                    isAutomaticFollowTail: isAutoFollowTail,
                                    followSession: capturedFollowSession,
                                    previousRevisionForPauseRestore: preApplyRevision,
                                    previousTailSnapshotForPauseRestore: preApplyTailSnapshot,
                                    previousPendingContentForPauseRestore: preApplyPendingMarkdown,
                                    completion: combinedCompletion
                                )
                            } else {
                                self.renderCurrentMode(force: force, completion: combinedCompletion)
                            }
                        } else if self.rendererBundleSchemeHandler == nil {
                            handedOffCompletion?(.failed)
                        } else if let handedOffCompletion {
                            self.pendingHandshakeReloadCompletions.append(handedOffCompletion)
                        }
                    } else {
                        // Keep `pendingMarkdown` in sync with the accepted disk revision even when
                        // the committed DOM already matches so switching to Source never displays
                        // an abandoned earlier failed revision (Q23-02).
                        self.pendingMarkdown = snapshot.content
                        self.prevMarkdown = nil
                        if self.suppressedDeferredRevision != nil,
                           snapshot.revision != self.suppressedDeferredBaselineRevision {
                            self.suppressedDeferredRevision = nil
                            self.suppressedDeferredBaselineRevision = nil
                            for notice in self.view.subviews.compactMap({ $0 as? IncidentNotice })
                                where !notice.isFallbackOverlay && notice.incidentForTesting.stage == "selection-deferred" {
                                notice.removeFromSuperview()
                            }
                        }
                        if let stale = self.stagedCommittedSnapshot {
                            self.discardStagedCandidate(generation: stale.generation)
                        }
                        readOwner.settle(.succeeded)
                    }
                } catch let error as CocoaError where error.code == .userCancelled {
                    readOwner.settle(.cancelled)
                } catch let unstableDecode as PreviewFileReader.UnstableDecodeError {
                    // R46 F-03: Mid-read file replacement caught during decoding routes through
                    // bounded resample without recording the replaced inode as a permanent error.
                    let observedSize = unstableDecode.observedSize
                    self.previewFileSize = max(self.previewFileSize, observedSize)
                    self.previewFileSizeState = .unstable(lastObserved: observedSize)
                    self.previewSizeObservationEpoch &+= 1
                    if unstableResampleAttempt < Self.maxUnstableTailResampleAttempts {
                        let nextAttempt = unstableResampleAttempt + 1
                        let handedOffCompletion = readOwner.takeCompletionForHandoff()
                        self.cancelPendingUnstableResample()
                        self.pendingUnstableResampleCompletion = handedOffCompletion
                        self.pendingUnstableResampleToken &+= 1
                        let resampleToken = self.pendingUnstableResampleToken
                        let workItem = DispatchWorkItem { [weak self] in
                            guard let self,
                                  self.pendingUnstableResampleToken == resampleToken else { return }
                            self.pendingUnstableResampleWorkItem = nil
                            let cb = self.pendingUnstableResampleCompletion
                            self.pendingUnstableResampleCompletion = nil
                            guard self.documentGeneration == capturedDocGen,
                                  self.currentURL == url else {
                                cb?(.cancelled)
                                return
                            }
                            self.reloadFromDisk(
                                force: force,
                                onlyIfChanged: false,
                                isAutomaticRecoveryRetry: true,
                                unstableResampleAttempt: nextAttempt,
                                completion: cb
                            )
                        }
                        self.pendingUnstableResampleWorkItem = workItem
                        self.lastScheduledUnstableResampleWorkItemForTesting = workItem
                        let delay = self.unstableResampleDelayForTesting ?? 0.08
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
                    } else {
                        self.handleRefreshFailure(
                            NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN)),
                            manual: force,
                            fromTail: following,
                            isAutomaticRecoveryRetry: isAutomaticRecoveryRetry,
                            isUnstableResampleExhaustion: true,
                            failedRevision: nil
                        )
                        readOwner.settle(.failed)
                    }
                } catch {
                    if self.pendingSearchRequest, case .unstable = self.previewFileSizeState {
                        self.pendingSearchRequest = false
                        self.pendingSearchRequestBoundToDocument = false
                        self.showFailure(.search)
                    }
                    self.handleRefreshFailure(error, manual: force, fromTail: following, isAutomaticRecoveryRetry: isAutomaticRecoveryRetry, failedRevision: openedRevision)
                    // If an early Follow refresh failed before ANY usable render (Preview OR Source)
                    // was submitted for this document, submit the already-read head once so the preview
                    // is never left blank/hidden without looping on failed initial renders (Q11-02, Q12-07, Q17-02).
                    if self.needsInitialRenderForCurrentDocument,
                       !self.hasCommittedUsableRenderForCurrentDocument,
                       self.pendingMarkdown != nil,
                       self.isWebViewLoaded {
                        self.renderCurrentMode(force: true)
                    }
                    readOwner.settle(.failed)
                }
            }
        }
    }

    private func handleRefreshFailure(
        _ error: Error,
        manual: Bool = false,
        fromTail: Bool = false,
        isAutomaticRecoveryRetry: Bool = false,
        isUnstableResampleExhaustion: Bool = false,
        failedRevision: PreviewFileRevision? = nil
    ) {
        pendingFollowStatusNoticeResolution = false
        // Q30-02: Invalidate any obsolete `.stable` size state and advance the observation epoch
        // whenever a current-generation refresh fails so Find never routes using an old small size
        // (preserving >32 MiB observed sizes for Finder routing while requiring a bounded fresh
        // probe before any in-range host launch).
        previewSizeObservationEpoch &+= 1
        if let failedRevision, failedRevision.size > UInt64(BoundedFileReader.documentLimit) {
            previewFileSize = failedRevision.size
            windowObservedFileSize = failedRevision.size
            previewFileSizeState = .unstable(lastObserved: failedRevision.size)
        } else if !isObservedBeyondAppLimit {
            previewFileSizeState = .unknown
        }
        let nsError = error as NSError
        let signature = SuppressedReloadFailureSignature(
            documentGeneration: documentGeneration,
            fromTail: fromTail,
            revision: failedRevision,
            errorDomain: nsError.domain,
            errorCode: nsError.code
        )
        let isDistinctFromSuppressed = !manual && followState.suspended && suppressedAutoReloadFailureSignature != signature
        if fromTail {
            // Keep Follow's three-attempt bound intact before marking this tail revision as failed;
            // recording failedContentRevision early caused automatic ticks 2 and 3 to skip the
            // revision and leave Follow silently stalled while still reporting live (Q17-01).
            guard followState.failedAttempt(manual: manual, distinctFromSuppressed: isDistinctFromSuppressed) else { return }
            lastReloadFailureOriginatedFromTail = true
            hasUnresolvedReloadContentFailure = true
            if let failedRevision {
                failedContentRevision = failedRevision
                failedContentOriginatedFromTail = true
            }
            reloadContentRecoveryRetryRemaining = 0
            lastPresentedReloadFailureSignature = signature
            suppressedAutoReloadFailureSignature = signature
            stopFollowing()
            showFailure(.reload, error: error)
            return
        }
        let previousFailedRevision = failedContentRevision
        let isSameFailedRevision = (failedRevision != nil && failedRevision == previousFailedRevision && failedContentOriginatedFromTail == false)
        let isSameFailedPathError = (failedRevision == nil && lastPresentedReloadFailureSignature == signature)
        hasUnresolvedReloadContentFailure = true
        if let failedRevision {
            failedContentRevision = failedRevision
            failedContentOriginatedFromTail = false
        } else {
            // Path/open failure has no opened descriptor revision: clear any stale content failure
            // revision so a replacement file appearing later is never skipped unread (Q19-01).
            failedContentRevision = nil
            failedContentOriginatedFromTail = false
        }
        // Grant the single automatic recovery retry only for head reads (never switching a failed
        // Follow tail read into an automatic head retry) and never replenish on an already-recorded
        // unchanged failing revision/path error or exhausted unstable resamples (Q15-04, Q16-01, Q19-01).
        // R42 F-09: If a replacement revision B was opened for the first time during A's recovery
        // retry and failed on its initial chunk read, grant B its own single bounded retry.
        let isFreshOpenedRevisionDuringRetry = isAutomaticRecoveryRetry
            && !isUnstableResampleExhaustion
            && failedRevision != nil
            && !isSameFailedRevision
        if (!isAutomaticRecoveryRetry && (manual || (!isSameFailedRevision && !isSameFailedPathError)))
            || isFreshOpenedRevisionDuringRetry {
            reloadContentRecoveryRetryRemaining = 1
        }
        guard followState.failedAttempt(manual: manual, distinctFromSuppressed: isDistinctFromSuppressed) else { return }
        lastPresentedReloadFailureSignature = signature
        suppressedAutoReloadFailureSignature = signature
        stopFollowing()
        showFailure(.reload, error: error)
    }

    internal var effectiveBlockCopyEnabledForTesting: Bool {
        committedShowCopyButtons && currentPreviewMode != .compact
    }

    internal func handleBlockCopyBodyForTesting(_ body: Any, pasteboard: NSPasteboard) -> Bool {
        let gen = activeCopyGeneration.isEmpty ? errorRegistry.scope.uuidString : activeCopyGeneration
        guard let request = BlockCopyBridge.request(body, generation: gen, enabled: committedShowCopyButtons && currentPreviewMode != .compact) else {
            return false
        }
        guard blockCopyBridge.acceptSequence(request) else { return false }
        return BlockCopyBridge.write(request.text, to: pasteboard)
    }

    internal func triggerDiagramActionForTesting(_ request: DiagramExportRequest) {
        guard let webView else { return }
        let generation = errorRegistry.scope.uuidString
        let canOpenInHostApp = !isObservedBeyondAppLimit
        diagramExportBridge.handleRequest(
            request,
            webView: webView,
            generation: generation,
            fileURL: currentURL,
            quickLook: true,
            canOpenInHostApp: canOpenInHostApp,
            noticeHostView: view,
            isCurrent: { [weak self] in self?.errorRegistry.scope.uuidString == generation },
            reload: { [weak self] in self?.reloadFileManually() }
        )
    }

    internal func triggerNativeExternalNavigationForTesting(_ url: URL) {
        if url.scheme == "http" || url.scheme == "https" {
            openExternalHTTPURL(url)
        }
    }

    internal func triggerFollowPollTickForTesting() {
        pollFileForChanges()
    }

    internal func triggerCheckForWaitingLinesForTesting() {
        checkForWaitingLines()
    }

    internal var isFollowPollBusyForTesting: Bool { activeFollowStatusPollToken != nil }
    internal var isRenderBusyForTesting: Bool { isRenderBusy }
    internal var isWaitingLinesProbeInFlightForTesting: Bool { activeWaitingLinesProbeToken != nil }
    internal var currentDocumentCanonicalPathForTesting: String? { currentDocumentCanonicalPath }
    internal var committedDocumentCanonicalPathForTesting: String? { committedDocumentCanonicalPath }
    internal var reloadContentRecoveryRetryRemainingForTesting: Int { reloadContentRecoveryRetryRemaining }
    internal var hasCommittedUsableRenderForTesting: Bool { hasCommittedUsableRenderForCurrentDocument }

    // MARK: - Internal Testing Helpers (Round 4 & Round 5 Slice 2)

    internal var effectiveAppearanceModeForTesting: AppearanceMode { effectiveAppearanceMode }
    internal var currentFileReadVersionForTesting: Int { fileReadVersion.current }
    internal var currentRenderVersionForTesting: Int { renderVersion.current }
    internal var currentWebViewEpochForTesting: Int { webViewEpoch }
    internal var activeCopyGenerationForTesting: String { activeCopyGeneration }
    internal var currentFeedbackScopeForTesting: String { errorRegistry.scope.uuidString }
    internal var isFollowEnabledForTesting: Bool { followState.enabled }
    internal var isFileReadInFlightForTesting: Bool { isFileReadInFlight }
    internal var hasKeyDownMonitorForTesting: Bool { keyDownEventMonitor != nil }
    internal var isRendererReloadNeededForTesting: Bool { rendererNeedsReload }
    internal var pendingZoomAfterHandshakeForTesting: CGFloat? { pendingZoomToApplyAfterHandshake }

    internal func startFollowingForTesting() {
        startFollowing()
    }

    internal func userStopsFollowingForTesting() {
        userStopsFollowing()
    }

    internal var followButtonAccessibilityLabelForTesting: String? {
        followButton?.accessibilityLabel()
    }

    internal var followButtonStateForTesting: NSControl.StateValue? {
        followButton?.state
    }

    internal func triggerManualReloadForTesting(completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        reloadFromDisk(force: true, completion: completion)
    }

    internal func triggerPollUnchangedCheckForTesting(completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        reloadFromDisk(force: false, onlyIfChanged: true, completion: completion)
    }

    internal func triggerLinkClickForTesting(_ href: String) {
        handleLinkClick(href: href)
    }

    internal func triggerSearchRequestForTesting() {
        requestSearch()
    }

    internal var isWebViewHiddenForTesting: Bool { webView?.isHidden ?? true }
    internal var hasCommittedPreviewForTesting: Bool { lastCommittedPreviewContent != nil }
    internal var lastCommittedPreviewContentForTesting: String? { lastCommittedPreviewContent }
    internal var lastToastMessageForTesting: String? {
        toastPresenter.currentMessageForTesting
    }
    internal var lastToastHintForTesting: String? {
        toastPresenter.currentHintForTesting
    }

    internal func triggerAutoPollReloadForTesting(completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        reloadFromDisk(force: false, onlyIfChanged: true, completion: completion)
    }

    internal func setWebViewLoadedForTesting(_ loaded: Bool) {
        if loaded {
            cancelHandshakeTimeout()
        }
        syntheticWebViewLoadedForTesting = loaded
        isWebViewLoaded = loaded
        didReceiveHandshakeForCurrentLoad = loaded
    }

    internal func simulateRendererReadyForTesting() {
        cancelHandshakeTimeout()
        didReceiveHandshakeForCurrentLoad = true
        isWebViewLoaded = true
        if let activeWebView = webView {
            let hasSavedSnapshot = currentURL.flatMap { ReadingJourneyStore.shared.state(for: $0) } != nil
            if let targetZoom = pendingZoomToApplyAfterHandshake {
                pendingZoomToApplyAfterHandshake = nil
                if !hasSavedSnapshot {
                    activeWebView.applyHydratedGlobalZoom(targetZoom)
                }
            }
        }
    }

    internal func toggleViewModeForTesting() {
        toggleViewMode()
    }

    internal func resetZoomForTesting() {
        resetZoom()
    }

    internal func toggleThemeForTesting() {
        toggleTheme()
    }

    internal func setPreviewModeForTesting(_ mode: PreviewMode) {
        currentPreviewMode = mode
    }

    internal func setPendingMarkdownForTesting(_ text: String, truncated: Bool = false, fileSize: UInt64? = nil) {
        pendingMarkdown = text
        previewIsTruncated = truncated
        displayedPreviewIsTruncated = truncated
        if let fileSize {
            previewFileSize = fileSize
            windowObservedFileSize = fileSize
            displayedPreviewFileSize = fileSize
            windowEndByte = fileSize
            displayedWindowEndByte = fileSize
            previewFileSizeState = .stable(fileSize)
            previewSizeObservationEpoch &+= 1
        }
        updateTruncationNotice(truncated, presentIncident: truncated)
    }

    internal func injectUsageTelemetryForTesting(
        _ telemetry: UsageTelemetry,
        clock: @escaping () -> Date = Date.init
    ) {
        usage.stop()
        usage = UsageTelemetrySession(source: "quicklook", telemetry: telemetry, clock: clock)
        if isViewLoaded {
            usage.attach(view, document: currentURL)
        }
    }

    internal func setUsageHostVisibleForTesting(_ visible: Bool) {
        usage.setHostVisible(visible)
    }

    internal func simulateUsageTickForTesting(seconds: Int = 1, now: Date = Date()) {
        usage.simulateTickForTesting(seconds: seconds, now: now)
    }

    internal var isUsageReadyForTesting: Bool { usageReady }

    internal func triggerUpdatePreviewModeForTesting() {
        updatePreviewMode()
    }

    internal func triggerPollForChangesForTesting() {
        pollFileForChanges()
    }

    internal func triggerOpenInAppFromLinkFailureForTesting() {
        showFailure(.link)
        if let notice = view.subviews.compactMap({ $0 as? IncidentNotice }).first(where: { $0.failureKind == .link }) {
            notice.performPrimaryRecoveryForTesting()
        }
    }

    internal func triggerPreflightDiagramOpenForTesting(completion: @escaping (DiagramOpenPreflightOutcome) -> Void) {
        guard let url = currentURL else {
            completion(.failed(CocoaError(.fileNoSuchFile)))
            return
        }
        preflightDiagramOpenForReading(
            url: url,
            capturedDocGen: documentGeneration,
            generation: errorRegistry.scope.uuidString,
            completion: completion
        )
    }

    internal var hasActiveReadingLimitRecheckForTesting: Bool {
        activeReadingLimitRecheckToken != nil
    }

    internal var hasActiveRenderOwnerForTesting: Bool { activeRenderOwner != nil }
    internal var stagedFeedbackGenerationForTesting: String? { stagedCommittedSnapshot?.generation }
    internal var previewFileSizeForTesting: UInt64 { previewFileSize }
    internal var workingPreviewIsTruncatedForTesting: Bool { previewIsTruncated }
    internal var truncationBottomInsetForTesting: CGFloat {
        guard let webView else { return 0 }
        return webView.frame.origin.y
    }
    internal var isTruncationLabelVisibleForTesting: Bool {
        guard let label = truncationNotice else { return false }
        return !label.isHidden
    }

    internal func hasVisibleFailureNoticeForTesting(kind: FailureKind) -> Bool {
        view.subviews.compactMap { $0 as? IncidentNotice }.contains { $0.failureKind == kind }
    }

    internal func setPreviewFileSizeStateFailedForTesting() {
        previewFileSizeState = .failed
        previewSizeObservationEpoch &+= 1
    }

    internal func setPreviewFileSizeStableForTesting(_ size: UInt64) {
        previewFileSize = size
        windowObservedFileSize = size
        previewFileSizeState = .stable(size)
        previewSizeObservationEpoch &+= 1
    }

    internal func bumpPreviewSizeObservationEpochForTesting(stillFailed: Bool) {
        if stillFailed {
            previewFileSizeState = .failed
        }
        previewSizeObservationEpoch &+= 1
    }

    internal func enableFollowAndSimulateCommittedForTesting(content: String) {
        setWebViewLoadedForTesting(true)
        pendingMarkdown = content
        lastCommittedPreviewContent = content
        hasCommittedUsableRenderForCurrentDocument = true
        followState.start()
        followState.paused = false
    }

    internal func triggerSameScopeAppendRenderForTesting(fullContent: String, appendedSuffix: String) {
        let baseLen = (lastCommittedPreviewContent ?? "").utf16.count
        pendingMarkdown = fullContent
        renderPendingMarkdown(
            appending: appendedSuffix,
            toLength: baseLen,
            isAutomaticFollowTail: true,
            followSession: followState.session
        )
    }
    internal var hasLoadedPreviewFileSizeForTesting: Bool { hasLoadedPreviewFileSize }
    internal var windowStartLineForTesting: Int { windowStartLine }
    internal var windowStartLineUnknownForTesting: Bool { windowStartLineUnknown }
    internal var committedWindowStartByteForTesting: UInt64 { lastCommittedWindowStartByte }

    internal func setWindowOffsetsForTesting(startByte: UInt64, startLine: Int, lineUnknown: Bool = false, omitsLeadingContent: Bool? = nil) {
        windowStartByte = startByte
        windowOmitsLeadingContent = omitsLeadingContent ?? (startByte > 0)
        windowStartLine = startLine
        windowStartLineUnknown = lineUnknown
    }

    internal func setCommittedWindowStartByteForTesting(_ startByte: UInt64, omitsLeadingContent: Bool? = nil) {
        lastCommittedWindowStartByte = startByte
        lastCommittedWindowOmitsLeadingContent = omitsLeadingContent ?? (startByte > 0)
    }

    internal func markCommittedVisibleRenderForTesting() {
        hasCommittedUsableRenderForCurrentDocument = true
        if pendingLegacyScrollWorkItem == nil {
            legacyScrollFallbackResolvedDocGen = documentGeneration
        }
        webView?.isHidden = false
    }

    internal func handleErrorFeedbackForTesting(_ body: [String: Any]) {
        errorRegistry.handle(body)
    }

    internal var canSaveReadingJourneyForTesting: Bool {
        !committedShowsTailWindow && !showsTailWindow && !followState.enabled
    }

    internal var displayedShowsTailOrIncompleteForTesting: Bool {
        displayedShowsTailOrIncomplete
    }

    internal func applyWindowForTesting(_ snapshot: PreviewFileReader.Snapshot, limit: Int = MarkdownPreviewPolicy.previewLimit) {
        applyWindow(snapshot, limit: limit, publishDisplayedImmediately: true)
    }

    internal func feedbackWindowScopeForTesting(
        url: URL?,
        snapshot: PreviewFileReader.Snapshot
    ) -> FeedbackPreviewWindowScope {
        currentFeedbackWindowMetadata(
            url: url,
            windowOmitsLeadingContent: snapshot.omitsLeadingContent,
            windowEndByte: snapshot.displayedEndByte,
            observedFileSize: snapshot.observedPostReadSize ?? snapshot.size,
            isTruncated: snapshot.isTruncated,
            hasIncompleteTrailingSequence: snapshot.hasIncompleteTrailingSequence,
            startLineUnknown: snapshot.prefixScanBounded
        ).scope
    }

    internal func triggerToggleThemeForTesting() {
        toggleTheme()
    }

    internal func triggerSystemAppearanceChangeForTesting() {
        systemAppearanceDidChange(Notification(name: Notification.Name("AppleInterfaceThemeChangedNotification")))
    }

    internal var currentResolvedThemeForTesting: String {
        currentThemeString()
    }

    internal var webViewForTesting: NativeMagnifyingWebView? { webView }

    internal func setCurrentURLForTesting(_ url: URL?) {
        currentURL = url
    }

    internal func setDocumentGenerationForTesting(_ gen: Int, canonicalPath: String, appliedReadingSnapshot: Bool = false) {
        documentGeneration = gen
        currentDocumentCanonicalPath = canonicalPath
        committedDocumentCanonicalPath = canonicalPath
        appliedReadingSnapshotDocGen = appliedReadingSnapshot ? gen : -1
        userInteractedReadingDocGen = -1
        pendingDeferredReadingRestoreDocGen = -1
        legacyScrollFallbackResolvedDocGen = -1
    }

    @discardableResult
    internal func handleReadingJourneyBodyForTesting(
        _ rawBody: Any,
        store: ReadingJourneyStore = .shared
    ) -> ReadingJourneyBridge.HandleResult {
        let activeCanonical = committedDocumentCanonicalPath ?? currentDocumentCanonicalPath
        let hasPendingRestoreSnapshot = appliedReadingSnapshotDocGen != documentGeneration
            && userInteractedReadingDocGen != documentGeneration
            && !committedShowsTailWindow
            && !showsTailWindow
            && !followState.enabled
            && (activeCanonical.flatMap { store.state(canonicalPath: $0) } != nil)
        let hasPendingLegacyFallback = hasPendingLegacyScrollFallback(
            forCanonicalPath: activeCanonical,
            docGen: documentGeneration
        )
        let outcome = ReadingJourneyBridge.handleBody(
            rawBody,
            webView: webView,
            url: currentURL,
            canonicalPath: activeCanonical,
            generation: errorRegistry.scope.uuidString,
            allowNavigation: false,
            allowSave: !committedShowsTailWindow && !showsTailWindow && !followState.enabled,
            suppressAutomaticSave: hasPendingRestoreSnapshot || hasPendingLegacyFallback,
            allowSynchronousPathResolution: false,
            store: store
        )
        if outcome.isUserInteraction {
            userInteractedReadingDocGen = documentGeneration
            legacyScrollFallbackResolvedDocGen = documentGeneration
            cancelPendingLegacyScrollFallback()
        }
        return outcome
    }

    internal func triggerReadingJourneyChangedForTesting() {
        readingJourneyDidChange(Notification(name: ReadingJourneyStore.changed))
    }

    internal func commitDOMGenerationAndApplyDeferredRestoreForTesting(generation: String) {
        hasCommittedUsableRenderForCurrentDocument = true
        commitDOMGeneration(generation)
        if pendingDeferredReadingRestoreDocGen == documentGeneration
            || appliedReadingSnapshotDocGen != documentGeneration {
            applyDeferredReadingSnapshotIfEligible()
        }
    }

    internal func scheduleLegacyScrollFallbackForTesting(
        savedScrollY: Double,
        url: URL,
        canonicalPath: String,
        delay: TimeInterval = 0.08
    ) {
        currentURL = url
        currentDocumentCanonicalPath = canonicalPath
        committedDocumentCanonicalPath = canonicalPath
        let capturedDocGen = documentGeneration
        let capturedRenderVersion = renderVersion.current
        let capturedURL = url
        cancelPendingLegacyScrollFallback()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingLegacyScrollWorkItem = nil
            guard self.documentGeneration == capturedDocGen,
                  self.renderVersion.isCurrent(capturedRenderVersion),
                  self.currentURL == capturedURL,
                  !self.followState.enabled,
                  self.appliedReadingSnapshotDocGen != capturedDocGen,
                  self.userInteractedReadingDocGen != capturedDocGen,
                  (ReadingJourneyStore.shared.state(canonicalPath: canonicalPath) == nil) else { return }
            self.legacyScrollAppliedForTesting?(savedScrollY)
        }
        pendingLegacyScrollWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    internal func simulateDOMCommittedForTesting(generation: String) {
        commitDOMGeneration(generation)
    }

    internal func simulateLinkClickForTesting(_ href: String) {
        handleLinkClick(href: href)
    }

    internal func setWebViewHiddenForTesting(_ hidden: Bool) {
        webView?.isHidden = hidden
    }

    internal func currentAllNoticesForTesting() -> [IncidentNotice] {
        view.subviews.compactMap { $0 as? IncidentNotice }
    }

    internal var legacyScrollFallbackResolvedDocGenForTesting: Int { legacyScrollFallbackResolvedDocGen }
    internal var isLegacyScrollFallbackResolvedForCurrentDocumentForTesting: Bool {
        legacyScrollFallbackResolvedDocGen == documentGeneration
    }

    internal func triggerPreviewRenderForTesting(completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        renderPendingMarkdown(completion: completion)
    }

    internal func triggerSourceRenderForTesting(completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        renderSourceView(completion: completion)
    }

    internal func currentLimitNoticesForTesting() -> [IncidentNotice] {
        view.subviews.compactMap { $0 as? IncidentNotice }
            .filter { $0.failureKind == .previewLimit || $0.failureKind == .previewLimitBeyondApp }
    }

    internal var truncationNoticeTextForTesting: String? { truncationNotice?.stringValue }
    internal var truncationNoticeAccessibilityLabelForTesting: String? { truncationNotice?.accessibilityLabel() }
    internal var isTruncationNoticeHiddenForTesting: Bool { truncationNotice?.isHidden ?? true }
    internal var activeImageResourceGenerationForTesting: Int { activeImageResourceGeneration }
    internal var isFollowPausedForTesting: Bool { followState.paused }
    internal var isFollowLinesWaitingForTesting: Bool { followState.linesWaiting }
    internal func setFollowPausedForTesting(enabled: Bool, paused: Bool, linesWaiting: Bool) {
        if enabled {
            followState.start()
            followState.paused = paused
            if linesWaiting {
                _ = followState.markLinesWaiting(in: followState.session)
            }
        } else {
            followState.stop()
        }
    }
    internal var windowStartByteForTesting: UInt64 { windowStartByte }
    internal var pendingMarkdownForTesting: String? { pendingMarkdown }
    internal var previewIsTruncatedForTesting: Bool { previewIsTruncated }
    internal func deliverRendererReadyHandshakeForTesting() {
        cancelHandshakeTimeout()
        didReceiveHandshakeForCurrentLoad = true
        isWebViewLoaded = true
        if !followState.enabled && showsTailWindow && isFileReadInFlight {
            return
        }
        let queued = pendingHandshakeReloadCompletions
        pendingHandshakeReloadCompletions.removeAll()
        renderCurrentMode { ok in
            for cb in queued { cb(ok) }
        }
    }
    /// Restores the committed revision and displayed window coordinates when an automatic Follow
    /// tail update is aborted because the user paused Follow in flight (Q24-03).
    private func restorePausedFollowPreviewState(
        revision: PreviewFileRevision?,
        tailSnapshot: PreviewFileReader.Snapshot?,
        pendingContent: String?,
        markWaitingInSession session: UUID?
    ) {
        self.previewRevision = revision ?? self.lastCommittedPreviewRevision
        self.lastTailSnapshot = tailSnapshot ?? self.lastCommittedTailSnapshot
        // R42 F-02: Clear any uncommitted retargeted canonical path and restore the committed path.
        self.pendingRenderCanonicalPath = nil
        if let committedPath = self.committedDocumentCanonicalPath {
            self.currentDocumentCanonicalPath = committedPath
        }
        self.pendingRenderCanonicalBaseDirectory = nil
        if let committedBase = self.committedDocumentCanonicalBaseDirectory {
            self.currentDocumentCanonicalBaseDirectory = committedBase
        }
        if let committed = self.lastCommittedPreviewContent ?? pendingContent {
            self.pendingMarkdown = committed
        }
        if self.hasCommittedUsableRenderForCurrentDocument {
            self.windowStartByte = self.displayedWindowStartByte
            self.windowOmitsLeadingContent = self.displayedWindowOmitsLeadingContent
            self.windowEndByte = self.displayedWindowEndByte
            self.windowStartLine = self.displayedWindowStartLine
            self.windowStartLineUnknown = self.displayedWindowStartLineUnknown
            self.windowObservedFileSize = self.displayedPreviewFileSize
            self.previewReadLimit = self.displayedReadLimit
            self.previewIsTruncated = self.displayedPreviewIsTruncated
            self.windowHasIncompleteTrailingSequence = self.displayedHasIncompleteTrailingSequence
        }
        if let session, self.followState.markLinesWaiting(in: session) {
            self.updateFollowButton()
            self.webView?.evaluateJavaScript(
                "window.quickLookFollowWaiting && window.quickLookFollowWaiting(true);",
                completionHandler: nil
            )
        }
        self.restoreRetainedPageUsageReadinessIfEligible()
    }

    internal var displayedWindowStartByteForTesting: UInt64 { displayedWindowStartByte }
    internal var previewRevisionForTesting: PreviewFileRevision? { previewRevision }
    internal var lastSubmittedRenderingPreferencesForTesting: WebRendererHost.RenderingPreferences? { lastSubmittedRenderingPreferences }
    internal func resumeFollowingForTesting() { resumeFollowing() }
    internal func triggerRevealDocumentInFinderForTesting(_ url: URL, onRevealed: (() -> Void)? = nil) {
        revealDocumentInFinderWithRecovery(url, onRevealed: onRevealed)
    }

    internal func simulateImageReadFailureForTesting(generation: Int) {
        localSchemeHandler?.onReadFailureWithGeneration?(generation)
    }

    internal var stagedCommittedSnapshotInfoForTesting: (generation: String, renderVersion: Int, imageResourceGeneration: Int?)? {
        guard let staged = stagedCommittedSnapshot else { return nil }
        return (staged.generation, staged.renderVersion, staged.imageResourceGeneration)
    }

    internal var incompleteImageAnalysisGenerationForTesting: Int? { incompleteImageAnalysisGeneration }
    internal var errorRegistryForTesting: RendererErrorRegistry { errorRegistry }
    internal var hasPendingSearchRequestForTesting: Bool { pendingSearchRequest }
    internal func setPreviewFileSizeStateForTesting(
        size: UInt64,
        unstable: Bool,
        suppressedRevision: PreviewFileRevision? = nil
    ) {
        previewFileSize = size
        previewFileSizeState = unstable ? .unstable(lastObserved: size) : .stable(size)
        if let suppressedRevision {
            failedContentRevision = suppressedRevision
            failedContentOriginatedFromTail = false
            hasUnresolvedReloadContentFailure = true
        }
    }
    internal func triggerReconcileRefreshedPreferencesForTesting(_ prefs: [String: Any], revision: UInt64) {
        reconcileRefreshedPreferences(prefs, revision: revision, forDocGen: documentGeneration)
    }
    internal var isObservedBeyondAppLimitForTesting: Bool { isObservedBeyondAppLimit }
    internal func recordObservedFileSizeForTesting(_ size: UInt64) {
        previewFileSize = size
        previewFileSizeState = size > UInt64(BoundedFileReader.documentLimit) ? .unstable(lastObserved: size) : .stable(size)
        previewSizeObservationEpoch &+= 1
    }
    internal func runDiagramPreflightForTesting(completion: @escaping (DiagramOpenPreflightOutcome) -> Void) {
        guard let url = currentURL else {
            completion(.failed(CocoaError(.fileNoSuchFile)))
            return
        }
        preflightDiagramOpenForReading(
            url: url,
            capturedDocGen: documentGeneration,
            generation: errorRegistry.scope.uuidString,
            completion: completion
        )
    }
    internal var isSearchSizeRecheckInFlightForTesting: Bool {
        activeSearchSizeRecheckToken != nil
    }
    internal func triggerCompactModeLimitRefreshForTesting() {
        currentPreviewMode = .compact
        refreshLimitRecovery()
    }
    internal func attachOpenNoticeForTesting() {
        let incident = errorRegistry.nativeFailure(.link)
        attachFailureNotice(kind: .link, incident: incident, capturedResourceGen: activeImageResourceGeneration)
    }
    internal var pendingRenderCanonicalPathForTesting: String? { pendingRenderCanonicalPath }
    internal var currentDocumentCanonicalBaseDirectoryForTesting: URL? { currentDocumentCanonicalBaseDirectory }
    internal var committedDocumentCanonicalBaseDirectoryForTesting: URL? { committedDocumentCanonicalBaseDirectory }
    internal var isWebViewLoadedForTesting: Bool { isWebViewLoaded }
    internal var localSchemeHandlerForTesting: LocalSchemeHandler? { localSchemeHandler }
    internal func triggerReloadFileManuallyActionForTesting() { reloadFileManually() }
    internal var isHandshakeTimerArmedForTesting: Bool { handshakeWorkItem != nil }
    internal var currentURLOriginallySymlinkForTesting: Bool? { currentURLOriginallySymlink }
    internal var followSuspendedByStatusProbeFailureForTesting: Bool { followSuspendedByStatusProbeFailure }
    internal func stopFollowingForTesting() { stopFollowing() }
    internal func triggerFollowTailReloadForTesting(completion: ((QuickLookReloadOutcome) -> Void)? = nil) {
        reloadFromDisk(force: false, onlyIfChanged: false, completion: completion)
    }
    internal var hasUserInteractedReadingForTesting: Bool { userInteractedReadingDocGen == documentGeneration }
}
