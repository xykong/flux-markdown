import SwiftUI
import AppKit
import Sparkle
import os.log

class AppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = OSLog(subsystem: "com.markdownquicklook.app", category: "App")
    static var isRegisterOnlyLaunch = false
    /// Test-injectable factory so tests can verify `--register-only` creates zero Sparkle updaters (H7-21).
    static var updaterFactoryForTesting: (() -> AppUpdaterController)?
    private var _updaterController: AppUpdaterController?

    /// Constructed lazily ONLY on the normal GUI path so `--register-only` never starts Sparkle (H7-21).
    var updaterController: AppUpdaterController? {
        guard !Self.isRegisterOnlyLaunch else { return nil }
        if _updaterController == nil {
            _updaterController = Self.updaterFactoryForTesting?() ?? AppUpdaterController()
        }
        return _updaterController
    }

    private var launchWelcomeWindow: NSWindowController?

    func applicationWillUpdate(_ notification: Notification) {
        DocumentMenuPolicy.reconcile(NSApp.mainMenu)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // H-07: Use non-blocking preference observation so stalled home-volume storage never
        // freezes all app windows on activation; async refresh publishes changes once disk responds.
        _ = AppearancePreference.shared.observePreferenceChangesNonBlockingWithRevision()
        FeedbackFollowUpController.shared.refresh()
    }

    /// Installs ErrorFeedback presenters and live general-draft lookup BEFORE the URL event handler
    /// so cold-start `report-error` / `follow-up` URLs never hit nil callbacks (H10-02, H10-18).
    func installFeedbackPresenters() {
        ErrorFeedback.materialPresenter = { FeedbackMaterialWindow.show($0) }
        ErrorFeedback.liveMaterialDraftProvider = { FeedbackMaterialWindow.liveDraft(for: $0) }
        ErrorFeedback.reportPrepared = { incident in
            Task { @MainActor in FeedbackFollowUpController.shared.register(incident) }
        }
        ErrorFeedback.showFollowUp = {
            Task { @MainActor in FeedbackFollowUpController.shared.show() }
        }
        // R58 H-01: Read the cached in-memory reply-tracking flag instead of blocking the main
        // thread with a synchronous `UserDefaults.standard.bool` read during error UI construction.
        ErrorFeedback.followRepliesEnabled = { FeedbackFollowUpController.shared.cachedFollowRepliesEnabledSnapshot }
        ErrorFeedback.setFollowReplies = { enabled in
            Task { @MainActor in FeedbackFollowUpController.shared.enable(enabled) }
        }
        ErrorFeedback.liveGeneralDraftSnapshotProvider = { incidentID in
            if Thread.isMainThread {
                return MainActor.assumeIsolated { GeneralFeedbackDraftStore.shared.liveMaterialDraft(for: incidentID) }
            }
            return DispatchQueue.main.sync {
                MainActor.assumeIsolated { GeneralFeedbackDraftStore.shared.liveMaterialDraft(for: incidentID) }
            }
        }
    }

    /// Executes the exact launch-time presenter and URL-event installation order so cold-start
    /// feedback URLs never arrive before presenters exist and tests can assert the sequence directly (H10-18, H17-37).
    static func performWillFinishLaunchingSequence(
        isRegisterOnlyLaunch: Bool,
        installNotificationDelegate: () -> Void,
        installPresenters: () -> Void,
        registerURLEventHandler: () -> Void
    ) {
        if !isRegisterOnlyLaunch {
            installNotificationDelegate()
            installPresenters()
        }
        registerURLEventHandler()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Install notification delegate and ErrorFeedback presenters synchronously before launch URL
        // events arrive so cold-start report-error requests and reply clicks are never dropped (H9-29, H10-18, H17-37).
        Self.performWillFinishLaunchingSequence(
            isRegisterOnlyLaunch: Self.isRegisterOnlyLaunch,
            installNotificationDelegate: {
                MainActor.assumeIsolated {
                    FeedbackFollowUpController.shared.installNotificationDelegateIfNeeded()
                }
            },
            installPresenters: {
                self.installFeedbackPresenters()
            },
            registerURLEventHandler: {
                NSAppleEventManager.shared().setEventHandler(
                    self,
                    andSelector: #selector(handleURLEvent(_:withReplyEvent:)),
                    forEventClass: AEEventClass(kInternetEventClass),
                    andEventID: AEEventID(kAEGetURL)
                )
            }
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Dispatch explicit `--register-only` launches before restoring pending feedback windows or history.
        if Self.isRegisterOnlyLaunch {
            NSApplication.shared.terminate(nil)
            return
        }

        _ = updaterController
        TabMRUController.shared.start()
        DocumentMenuPolicy.startObserving()
        ErrorFeedback.supplementProvider = { incident, completion in
            DispatchQueue.global(qos: .utility).async {
                let summary = QuickLookRegistration.diagnosticSummary()
                var fields: [String: String] = [:]
                for line in summary.components(separatedBy: "\n") where line.hasPrefix("- ") {
                    let parts = line.dropFirst(2).components(separatedBy: ": ")
                    if parts.count == 2 { fields[parts[0]] = parts[1] }
                }
                var enriched = incident
                enriched.quickLookCheck = IncidentQuickLookCheck(date: Date(), fields: IncidentQuickLookCheck.sanitize(fields))
                completion(enriched)
            }
        }
        installFeedbackPresenters()
        ErrorFeedback.isRestoredAttachmentStillValid = { incidentID, key in
            MainActor.assumeIsolated {
                FeedbackFollowUpController.shared.isAttachmentKeyStillValid(incidentID: incidentID, key: key)
            }
        }
        Task { @MainActor in FeedbackFollowUpController.shared.start() }
        ErrorFeedback.restorePendingUploads()
        if !FeedbackPanelStyle.isRunningUnderXCTest {
            Task { @MainActor in
                GeneralFeedbackDraftStore.shared.reconcileStartupRecoveryOnLaunch()
            }
            QuickLookRepairController.shared.runStartupReconciliation()
        }
        _ = StarReminderStore.shared
        NotificationCenter.default.addObserver(forName: Notification.Name("FluxMarkdown.TestQuickLook"), object: nil, queue: .main) { _ in
            QuickLookSelfTest.shared.show()
        }
        os_log("Sparkle updater controller initialized", log: AppDelegate.logger, type: .info)

        RecentDocumentHistory.shared.migrate(NSDocumentController.shared.recentDocumentURLs)
        UpdateRestorationManager.shared.restoreLastOpenedFile()
        showWelcomeIfRestorationWasSkipped()
    }

    /// Evaluates whether the launch-time fallback Welcome window should be presented, keeping the
    /// preference-read timeout fallback (`false`) aligned with `LaunchRestorationApplication` so a
    /// slow preference read can never both decline saved-window restoration and suppress Welcome (R58 H-03).
    static func evaluateWelcomeFallbackAfterLaunch(
        store: UserDefaults = .standard,
        timeout: TimeInterval = 0.25,
        delay: TimeInterval = 0.25,
        hasOpenDocuments: @escaping () -> Bool = { !NSDocumentController.shared.documents.isEmpty },
        hasVisibleMainWindow: @escaping () -> Bool = { NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) },
        presentWelcome: @escaping () -> Void
    ) {
        LaunchDocumentRestoration.readEnabledAsync(in: store, timeout: timeout, fallback: false) { enabled in
            guard !enabled || LaunchRestorationApplication.didDeclineRestoreWindowDuringLaunch else { return }

            // In a Resume launch, SwiftUI on some macOS versions doesn't create its
            // WindowGroup when AppKit declines the saved window. Let SwiftUI and any
            // explicit open event run first, then supply the same welcome view if needed.
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.0, delay)) {
                LaunchDocumentRestoration.readEnabledAsync(in: store, timeout: timeout, fallback: false) { stillEnabled in
                    guard (!stillEnabled || LaunchRestorationApplication.didDeclineRestoreWindowDuringLaunch),
                          !hasOpenDocuments(),
                          !hasVisibleMainWindow() else { return }
                    presentWelcome()
                }
            }
        }
    }

    private func showWelcomeIfRestorationWasSkipped() {
        guard !FeedbackPanelStyle.isRunningUnderXCTest else { return }

        // R54 Q-04 & R58 H-03: Read `reopenDocumentsOnLaunch` off the main thread under a bounded
        // deadline with explicit `fallback: false` matching `LaunchRestorationApplication` so cold
        // launch neither blocks on `cfprefsd` nor leaves the app with zero windows on timeout.
        Self.evaluateWelcomeFallbackAfterLaunch(store: .standard) { [weak self] in
            guard let self else { return }
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 620),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "FluxMarkdown"
            window.isRestorable = false
            window.contentViewController = NSHostingController(rootView: WelcomeView())
            window.center()
            let controller = NSWindowController(window: window)
            self.launchWelcomeWindow = controller
            controller.showWindow(nil)
        }
    }

    /// Monotonic arrival sequence assigned on URL-event receipt BEFORE async path resolution
    /// so a slow symlink alias never overtakes a newer document handoff (H22-06).
    private var nextURLEventArrivalSequence: UInt64 = 0
    /// Serializes unified arrival-sequence checks and mutations across position, search, and
    /// window-placement stores per canonical document (H26-10), plus requested-URL pre-resolution
    /// arrival sequences so a late resolution failure never covers a newer successful open (H29-18).
    private static let openRequestSequenceLock = NSLock()
    private static var latestArrivalSequenceByRequestedPath: [String: UInt64] = [:]
    private static var inFlightCountByRequestedPath: [String: Int] = [:]
    private static var requestedPathOrder: [String] = []
    private static let maxIdleRequestedPathEntries = 256

    /// One-shot ref-counted lease pinning a requested path's high-water arrival sequence for as
    /// long as any resolution or open callback for that path remains unresolved (R54 Host F-01).
    internal final class RequestedURLArrivalLease: @unchecked Sendable {
        private let requestedPath: String
        private let stateLock = NSLock()
        private var finished = false

        fileprivate init(requestedPath: String) {
            self.requestedPath = requestedPath
        }

        func finish() {
            stateLock.lock()
            if finished {
                stateLock.unlock()
                return
            }
            finished = true
            stateLock.unlock()
            AppDelegate.endRequestedURLArrival(for: requestedPath)
        }

        deinit {
            finish()
        }
    }

    internal static func resetRequestedURLOpenSequencesForTesting() {
        openRequestSequenceLock.withLock {
            latestArrivalSequenceByRequestedPath.removeAll()
            inFlightCountByRequestedPath.removeAll()
            requestedPathOrder.removeAll()
        }
    }

    internal static func inFlightRequestedPathCountForTesting(for requestedPath: String) -> Int {
        openRequestSequenceLock.withLock {
            inFlightCountByRequestedPath[requestedPath] ?? 0
        }
    }

    internal static func requestedPathSequenceCountForTesting() -> Int {
        openRequestSequenceLock.withLock {
            latestArrivalSequenceByRequestedPath.count
        }
    }

    private static func evictExcessIdleRequestedPathsLocked() {
        var idx = 0
        while requestedPathOrder.count > maxIdleRequestedPathEntries && idx < requestedPathOrder.count {
            let candidate = requestedPathOrder[idx]
            if inFlightCountByRequestedPath[candidate, default: 0] == 0 {
                requestedPathOrder.remove(at: idx)
                latestArrivalSequenceByRequestedPath.removeValue(forKey: candidate)
            } else {
                idx += 1
            }
        }
    }

    internal static func beginRequestedURLArrival(_ sequence: UInt64, for requestedPath: String) -> RequestedURLArrivalLease {
        openRequestSequenceLock.withLock {
            let current = latestArrivalSequenceByRequestedPath[requestedPath] ?? 0
            if sequence >= current {
                latestArrivalSequenceByRequestedPath[requestedPath] = sequence
            }
            inFlightCountByRequestedPath[requestedPath, default: 0] += 1
            if let existingIdx = requestedPathOrder.firstIndex(of: requestedPath) {
                requestedPathOrder.remove(at: existingIdx)
            }
            requestedPathOrder.append(requestedPath)
            evictExcessIdleRequestedPathsLocked()
        }
        return RequestedURLArrivalLease(requestedPath: requestedPath)
    }

    private static func endRequestedURLArrival(for requestedPath: String) {
        openRequestSequenceLock.withLock {
            let remaining = (inFlightCountByRequestedPath[requestedPath] ?? 0) - 1
            if remaining <= 0 {
                inFlightCountByRequestedPath.removeValue(forKey: requestedPath)
            } else {
                inFlightCountByRequestedPath[requestedPath] = remaining
            }
            evictExcessIdleRequestedPathsLocked()
        }
    }

    static func isRequestedURLArrivalCurrent(_ sequence: UInt64, for requestedPath: String) -> Bool {
        openRequestSequenceLock.withLock {
            guard let latest = latestArrivalSequenceByRequestedPath[requestedPath] else {
                return false
            }
            return sequence >= latest
        }
    }

    /// Injectable presenter hook for isolated open-failure tests so superseded URL requests can be
    /// verified without opening modal alerts (`H28-13`).
    internal static var presentOpenFailureForTesting: ((ErrorIncident, String) -> Void)?

    internal func handleDocumentOpenRequest(
        _ request: DocumentOpenRequest,
        positionStore: DocumentPositionStore = .shared,
        searchStore: DocumentPositionStore = .searchRequests,
        placementStore: DocumentWindowPlacementStore = .shared,
        sequencer: RecentDocumentOpenSequencer = .shared,
        resolveCanonical: (@escaping (URL, @escaping (Result<(url: URL, canonicalPath: String), Error>) -> Void) -> Void) = { url, cb in
            DocumentOpenSupport.resolveForOpeningWithCanonicalPathAsync(url, completion: cb)
        },
        openDocument: ((URL, @escaping (NSDocument?, Bool, Error?) -> Void) -> Void)? = nil,
        onSuperseded: (() -> Void)? = nil
    ) {
        let arrivalSeq = DocumentPositionStore.nextArrivalSequence()
        let requestedPath = request.fileURL.standardizedFileURL.path
        let openRequestID = UUID()
        // R60 H-F04 & R62 H-F02: An independent document URL open must never be suppressed by an
        // earlier superseded Open Recent request and tracks in-flight / adopted document ownership.
        sequencer.clearSuppressedScenePath(request.fileURL)
        sequencer.registerInFlightOpen(openRequestID, paths: [requestedPath])
        let arrivalLease = Self.beginRequestedURLArrival(arrivalSeq, for: requestedPath)
        func finishRequest() {
            sequencer.finishInFlightOpen(openRequestID)
            arrivalLease.finish()
        }
        nextURLEventArrivalSequence = arrivalSeq
        os_log("Document URL request received; seq=%llu position=%{public}@ placement=%{public}d", type: .info,
               arrivalSeq, request.position == nil ? "none" : "explicit", request.windowPlacement == nil ? 0 : 1)
        let performOpen: (URL, @escaping (NSDocument?, Bool, Error?) -> Void) -> Void = openDocument ?? { url, cb in
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true, completionHandler: cb)
        }
        resolveCanonical(request.fileURL) { result in
            switch result {
            case .failure(let error):
                // H29-18: Check per-requested-URL arrival sequence BEFORE starting failure capture
                // AND immediately before presenting so a late resolution error never covers a newer
                // successful open for the same file URL, while preserving errors for distinct files!
                guard Self.isRequestedURLArrivalCurrent(arrivalSeq, for: requestedPath) else {
                    finishRequest()
                    onSuperseded?()
                    return
                }
                DocumentOpenSupport.captureOpenFailureAsync(error, for: request.fileURL) { incident in
                    defer { finishRequest() }
                    guard Self.isRequestedURLArrivalCurrent(arrivalSeq, for: requestedPath) else {
                        onSuperseded?()
                        return
                    }
                    let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: request.fileURL) {
                        NSDocumentController.shared.openDocument(nil)
                    }
                    if let testPresenter = Self.presentOpenFailureForTesting {
                        testPresenter(incident, recovery.title)
                    } else {
                        ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                    }
                }
            case .success(let resolved):
                let resolvedURL = resolved.url
                let canonicalPath = resolved.canonicalPath
                sequencer.addInFlightOpenPaths(openRequestID, paths: [resolvedURL.standardizedFileURL.path, canonicalPath])
                // H33-08: Verify BOTH the requested-path sequence AND the canonical-path sequence
                // on successful resolution so a delayed open for a retargeted symlink (`current.md`
                // A -> B) never overtakes a newer open for the same symlink while unrelated paths
                // remain completely independent.
                guard Self.isRequestedURLArrivalCurrent(arrivalSeq, for: requestedPath) else {
                    finishRequest()
                    onSuperseded?()
                    return
                }
                // Sequence every request ONCE per canonical document across position, search, and
                // window-placement stores, clearing omitted older intents whenever a newer arrival
                // supersedes them so delayed aliases never apply stale Find or frame state (H10-05, H22-06, H26-10, H27-12).
                guard let accepted = Self.acceptDocumentOpenIntents(
                    for: resolvedURL,
                    canonicalPath: canonicalPath,
                    requestedPath: requestedPath,
                    arrivalSequence: arrivalSeq,
                    position: request.position,
                    wantsSearch: request.wantsSearch,
                    windowPlacement: request.windowPlacement,
                    positionStore: positionStore,
                    searchStore: searchStore,
                    placementStore: placementStore
                ) else {
                    finishRequest()
                    onSuperseded?()
                    return
                }
                let id = accepted.positionID
                let searchID = accepted.searchID
                let placementID = accepted.placementID
                sequencer.clearSuppressedScenePath(resolvedURL)
                performOpen(resolvedURL) { document, alreadyOpen, error in
                    DispatchQueue.main.async {
                        if let error {
                            if let id { positionStore.discard(for: resolvedURL, id: id, canonicalPath: canonicalPath) }
                            if let searchID { searchStore.discard(for: resolvedURL, id: searchID, canonicalPath: canonicalPath) }
                            if let placementID { placementStore.discard(for: resolvedURL, id: placementID, canonicalPath: canonicalPath) }
                            // H28-13 & H33-08: Check BOTH requested-path and canonical arrival
                            // sequences BEFORE starting failure capture AND before presenting so a
                            // superseded open never displays a stale error over a newer open!
                            guard Self.isRequestedURLArrivalCurrent(arrivalSeq, for: requestedPath),
                                  Self.isDocumentOpenArrivalCurrent(
                                arrivalSeq,
                                forCanonicalPath: canonicalPath,
                                positionStore: positionStore,
                                searchStore: searchStore,
                                placementStore: placementStore
                            ) else {
                                finishRequest()
                                onSuperseded?()
                                return
                            }
                            DocumentOpenSupport.captureOpenFailureAsync(error, for: resolvedURL) { incident in
                                defer { finishRequest() }
                                guard Self.isRequestedURLArrivalCurrent(arrivalSeq, for: requestedPath),
                                      Self.isDocumentOpenArrivalCurrent(
                                    arrivalSeq,
                                    forCanonicalPath: canonicalPath,
                                    positionStore: positionStore,
                                    searchStore: searchStore,
                                    placementStore: placementStore
                                ) else {
                                    onSuperseded?()
                                    return
                                }
                                let recovery = DocumentOpenSupport.recoveryAction(for: incident, targetURL: resolvedURL) {
                                    NSDocumentController.shared.openDocument(nil)
                                }
                                if let testPresenter = Self.presentOpenFailureForTesting {
                                    testPresenter(incident, recovery.title)
                                } else {
                                    ErrorFeedback.present(incident, recoveryTitle: recovery.title, recovery: recovery.action)
                                }
                            }
                            return
                        }
                        defer { finishRequest() }
                        let stillCurrent = Self.isRequestedURLArrivalCurrent(arrivalSeq, for: requestedPath)
                            && Self.isDocumentOpenArrivalCurrent(
                                arrivalSeq,
                                forCanonicalPath: canonicalPath,
                                positionStore: positionStore,
                                searchStore: searchStore,
                                placementStore: placementStore
                            )
                        guard stillCurrent else {
                            if let id { positionStore.discard(for: resolvedURL, id: id, canonicalPath: canonicalPath) }
                            if let searchID { searchStore.discard(for: resolvedURL, id: searchID, canonicalPath: canonicalPath) }
                            if let placementID { placementStore.discard(for: resolvedURL, id: placementID, canonicalPath: canonicalPath) }
                            onSuperseded?()
                            return
                        }
                        if let document {
                            sequencer.markDocumentAdopted(document)
                        }
                        let targetWindow = document?.windowControllers.first?.window
                        if alreadyOpen, let window = targetWindow {
                            WindowAccessor.applyPendingSearchPlacement(to: window, for: resolvedURL, canonicalPath: canonicalPath, store: placementStore)
                        }
                        var userInfo: [AnyHashable: Any] = [
                            "canonicalPath": canonicalPath,
                            "arrivalSequence": arrivalSeq
                        ]
                        // H34-05: Route position/Find notifications to the selected destination window
                        // so a second open window of the same file does not scroll or steal Find focus.
                        if let targetWindowNumber = targetWindow?.windowNumber {
                            userInfo["targetWindowNumber"] = targetWindowNumber
                        }
                        NotificationCenter.default.post(
                            name: DocumentPositionStore.notification,
                            object: resolvedURL,
                            userInfo: userInfo
                        )
                    }
                }
            }
        }
    }

    struct AcceptedDocumentOpenIntents {
        let positionID: UUID?
        let searchID: UUID?
        let placementID: UUID?
    }

    /// Atomically sequences a document open arrival across position, search, and window-placement
    /// stores under `openRequestSequenceLock`, advancing all three and clearing omitted older
    /// intents whenever `arrivalSequence` is still current for BOTH `requestedPath` and `canonicalPath` (H26-10, H27-12, H33-08).
    static func acceptDocumentOpenIntents(
        for resolvedURL: URL,
        canonicalPath: String,
        requestedPath: String? = nil,
        arrivalSequence: UInt64,
        position: DocumentPosition?,
        wantsSearch: Bool,
        windowPlacement: SearchWindowPlacement?,
        positionStore: DocumentPositionStore = .shared,
        searchStore: DocumentPositionStore = DocumentPositionStore.searchRequests,
        placementStore: DocumentWindowPlacementStore = .shared
    ) -> AcceptedDocumentOpenIntents? {
        openRequestSequenceLock.withLock {
            if let requestedPath {
                guard let latest = latestArrivalSequenceByRequestedPath[requestedPath],
                      arrivalSequence >= latest else {
                    return nil
                }
            }
            guard positionStore.isArrivalCurrent(arrivalSequence, forCanonicalPath: canonicalPath),
                  searchStore.isArrivalCurrent(arrivalSequence, forCanonicalPath: canonicalPath),
                  placementStore.isArrivalCurrent(arrivalSequence, forCanonicalPath: canonicalPath) else {
                return nil
            }
            let posID: UUID?
            if let position {
                posID = positionStore.setIfNewer(position, for: resolvedURL, canonicalPath: canonicalPath, arrivalSequence: arrivalSequence)
            } else {
                _ = positionStore.recordArrivalIfNewer(for: resolvedURL, canonicalPath: canonicalPath, arrivalSequence: arrivalSequence)
                posID = nil
            }
            let searchID: UUID?
            if wantsSearch {
                searchID = searchStore.setIfNewer(.search, for: resolvedURL, canonicalPath: canonicalPath, arrivalSequence: arrivalSequence)
            } else {
                _ = searchStore.recordArrivalIfNewer(for: resolvedURL, canonicalPath: canonicalPath, arrivalSequence: arrivalSequence)
                searchID = nil
            }
            let placementID: UUID?
            if let windowPlacement {
                placementID = placementStore.setIfNewer(windowPlacement, for: resolvedURL, canonicalPath: canonicalPath, arrivalSequence: arrivalSequence)
            } else {
                _ = placementStore.recordArrivalIfNewer(for: resolvedURL, canonicalPath: canonicalPath, arrivalSequence: arrivalSequence)
                placementID = nil
            }
            return AcceptedDocumentOpenIntents(positionID: posID, searchID: searchID, placementID: placementID)
        }
    }

    static func isDocumentOpenArrivalCurrent(
        _ arrivalSequence: UInt64,
        forCanonicalPath canonicalPath: String,
        positionStore: DocumentPositionStore = .shared,
        searchStore: DocumentPositionStore = DocumentPositionStore.searchRequests,
        placementStore: DocumentWindowPlacementStore = .shared
    ) -> Bool {
        openRequestSequenceLock.withLock {
            positionStore.isArrivalCurrent(arrivalSequence, forCanonicalPath: canonicalPath)
                && searchStore.isArrivalCurrent(arrivalSequence, forCanonicalPath: canonicalPath)
                && placementStore.isArrivalCurrent(arrivalSequence, forCanonicalPath: canonicalPath)
        }
    }

    @objc func handleURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        guard let urlString = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: urlString) else {
            os_log("Invalid URL event received", log: AppDelegate.logger, type: .error)
            return
        }

        if PromotionAttributionController.shared.receive(url) { return }
        if ErrorFeedback.receive(url) { return }

        guard let request = DocumentOpenRequest(url: url) else { return }
        handleDocumentOpenRequest(request)
    }

    func application(_ application: NSApplication, openFile filename: String) -> Bool {
        // Do NOT record `lastOpenedFile` before opening succeeds; `DocumentPreviewScene.onAppear`
        // persists only confirmed open documents so failed opens never become update-restore targets (H9-15).
        return false
    }

    /// Injectable termination hooks for deterministic testing of bounded async shutdown flushes (H9-16, H9-30, H10-03, H10-19, H10-21, H10-23, Q11-07, Q11-09).
    static var terminationFlushTimeoutForTesting: TimeInterval?
    static var terminationFailureDeciderForTesting: ((Bool, Bool) -> Bool)?
    static var terminationFailureDeciderDetailedForTesting: ((Bool, Bool, Bool) -> Bool)?
    static var terminationFailureDeciderFullForTesting: ((AppearancePreference.SharedPreferenceFlushResult, Bool, Bool) -> Bool)?
    static var terminationPrefFlusherForTesting: ((TimeInterval, @escaping (Bool) -> Void) -> Void)?
    static var terminationPrefDetailedFlusherForTesting: ((TimeInterval, @escaping (AppearancePreference.SharedPreferenceFlushResult) -> Void) -> Void)?
    static var terminationFollowUpFlusherForTesting: ((TimeInterval, @escaping (Bool) -> Void) -> Void)?
    static var terminationTelemetryFlusherForTesting: ((TimeInterval, @escaping (Bool) -> Void) -> Void)?
    static var terminationPublicationFlusherForTesting: ((TimeInterval, @escaping (Bool) -> Void) -> Void)?
    static var terminationQuickLookRepairFlusherForTesting: ((TimeInterval, @escaping (Bool) -> Void) -> Void)?
    static var terminationErrorHistoryClearFlusherForTesting: ((TimeInterval, @escaping (Bool) -> Void) -> Void)?
    static var terminationMaterialSpillFlusherForTesting: ((TimeInterval, @escaping (Bool) -> Void) -> Void)?
    static var terminationFailedSaveRecoveryFlusherForTesting: ((TimeInterval, @escaping (GeneralFeedbackDraftStore.RecoveryPersistenceFlushResult) -> Void) -> Void)?
    static var terminationLocalStateFlusherForTesting: ((TimeInterval, @escaping (Bool) -> Void) -> Void)?
    static var terminationNeedsFlushOverrideForTesting: (prefs: Bool, followUp: Bool, telemetry: Bool)?
    static var terminationNeedsPublicationFlushOverrideForTesting: Bool?
    static var terminationNeedsFailedSaveRecoveryFlushOverrideForTesting: Bool?
    static var terminationNeedsQuickLookRepairFlushOverrideForTesting: Bool?
    static var terminationNeedsErrorHistoryClearFlushOverrideForTesting: Bool?
    static var terminationNeedsMaterialSpillFlushOverrideForTesting: Bool?
    static var terminationNeedsLocalStateFlushOverrideForTesting: Bool?
    /// Test hook inspecting the exact quit warning message, informative text, and captured incident stage (H14-06, H14-25).
    static var terminationWarningAlertPresenterForTesting: ((NSAlert, ErrorIncident) -> NSApplication.ModalResponse)?
    static var terminationReplyHandlerForTesting: ((Bool) -> Void)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.isRegisterOnlyLaunch { return .terminateNow }
        let needsPrefFlush = Self.terminationNeedsFlushOverrideForTesting?.prefs ?? AppearancePreference.shared.hasPendingSharedPreferenceWrites
        // Capture the active OR unacknowledged failed telemetry write batch atomically so a
        // failing opt-out write finishing before its UI callback never slips through `.terminateNow` (Q11-09, H11-06, H12-01).
        let capturedTelemetryBatchID = UsageTelemetry.shared.capturePendingPreferenceWriteBatchID()
        let needsTelemetryFlush = Self.terminationNeedsFlushOverrideForTesting?.telemetry ?? (capturedTelemetryBatchID != nil)
        let hasPendingRelaunch = MainActor.assumeIsolated {
            AppRelaunchCoordinator.shared.hasPendingConfirmedRelaunch
        }
        let initialFollowUpNeedsFlush = Self.terminationNeedsFlushOverrideForTesting?.followUp ?? MainActor.assumeIsolated {
            FeedbackFollowUpController.shared.hasPendingTerminationPersistence
        }
        let followUpIsRefreshing = MainActor.assumeIsolated {
            FeedbackFollowUpController.shared.isRefreshingForTesting
        }
        // Track confirmed Save Report / HTML / ZIP / draft writes queued on DestinationPublicationQueue
        // so quitting never silently abandons a confirmed file save (H13-02, H14-05).
        let needsPublicationFlush: Bool = {
            if let explicit = Self.terminationNeedsPublicationFlushOverrideForTesting { return explicit }
            if Self.terminationNeedsFlushOverrideForTesting != nil { return false }
            return DestinationPublicationQueue.shared.hasPendingConfirmedWrites
        }()
        // Defer quit while a GUI Quick Look repair is actively mutating/restoring system handlers (H14-03).
        let needsQuickLookRepairFlush: Bool = {
            if let explicit = Self.terminationNeedsQuickLookRepairFlushOverrideForTesting { return explicit }
            if Self.terminationNeedsFlushOverrideForTesting != nil { return false }
            return QuickLookRepairController.shared.hasPendingRepair
        }()
        // Defer quit while an asynchronous Clear Error History write is still pending (H14-07).
        let needsErrorHistoryClearFlush: Bool = {
            if let explicit = Self.terminationNeedsErrorHistoryClearFlushOverrideForTesting { return explicit }
            if Self.terminationNeedsFlushOverrideForTesting != nil { return false }
            return ErrorFeedback.store.hasPendingClear
        }()
        // Defer quit while a materials window is actively spilling a draft to disk, has an
        // unacknowledged failed spill batch pending recovery, has an open/preserved materials
        // editor with unsaved user edits, OR has unsaved active/archived general report drafts
        // that must be durably preserved before exit or Restart Now (H16-16, H17-04, H20-03, H34-02, H-01).
        let capturedMaterialSpillBatchID: UInt64? = {
            if Self.terminationNeedsFlushOverrideForTesting != nil { return nil }
            let openBatch = FeedbackMaterialWindow.beginSpillSavesForOpenWindowsOnTermination()
            let (generalBatch, handledGeneralIDs) = MainActor.assumeIsolated {
                GeneralFeedbackDraftStore.shared.persistUnsavedDraftsOnTerminationWithHandledIDs()
            }
            // H-01: Exclude every incident already scheduled with merged parent edits by
            // `persistUnsavedDraftsOnTerminationWithHandledIDs` so the closed-materials pass
            // never cancels and overwrites newer parent notes/opt-out with an older cached copy!
            let closedBatch = FeedbackMaterialWindow.persistClosedPreservedMaterialsOnTermination(excluding: handledGeneralIDs)
            return closedBatch ?? generalBatch ?? openBatch ?? FeedbackMaterialWindow.capturePendingSpillSaveBatchID()
        }()
        let needsMaterialSpillFlush: Bool = {
            if let explicit = Self.terminationNeedsMaterialSpillFlushOverrideForTesting { return explicit }
            if Self.terminationNeedsFlushOverrideForTesting != nil { return false }
            return capturedMaterialSpillBatchID != nil
        }()
        // Defer quit while a failed-report recovery spill or recovery index commit is pending (H25-13, R62 H-F09).
        let needsFailedSaveRecoveryFlush: Bool = {
            if let explicit = Self.terminationNeedsFailedSaveRecoveryFlushOverrideForTesting { return explicit }
            if Self.terminationNeedsFlushOverrideForTesting != nil { return false }
            return GeneralFeedbackDraftStore.shared.hasPendingRecoveryPersistence
        }()
        // R58 H-02, Q-04 & R61 H-F04: Defer quit while asynchronous Star reminder, recent-document
        // history, Control-Tab MRU, or reading-position snapshot writes are still pending off-main
        // so opt-outs, recent history, and scroll/zoom checkpoints survive immediate Cmd-Q or relaunch.
        let needsLocalStateFlush: Bool = {
            if let explicit = Self.terminationNeedsLocalStateFlushOverrideForTesting { return explicit }
            if Self.terminationNeedsFlushOverrideForTesting != nil { return false }
            return StarReminderStore.shared.hasPendingPersistence
                || RecentDocumentHistory.shared.hasPendingPersistence
                || TabMRUSwitching.hasPendingPersistence
                || ReadingJourneyStore.shared.hasPendingPersistence
        }()
        let willDeferTermination = needsPrefFlush || initialFollowUpNeedsFlush || needsTelemetryFlush || needsPublicationFlush || needsQuickLookRepairFlush || needsErrorHistoryClearFlush || needsMaterialSpillFlush || needsFailedSaveRecoveryFlush || needsLocalStateFlush || hasPendingRelaunch
        guard willDeferTermination else {
            return .terminateNow
        }
        // Freeze new follow-up work BEFORE sampling pending follow-up writes on EVERY deferred quit
        // so an in-flight refresh cannot accept/merge new replies while other subsystems flush (H12-12).
        let frozeFollowUp: Bool
        if Self.terminationNeedsFlushOverrideForTesting == nil || followUpIsRefreshing || initialFollowUpNeedsFlush {
            MainActor.assumeIsolated {
                FeedbackFollowUpController.shared.freezeForTermination()
            }
            frozeFollowUp = true
        } else {
            frozeFollowUp = false
        }
        let needsFollowUpFlush = Self.terminationNeedsFlushOverrideForTesting?.followUp ?? MainActor.assumeIsolated {
            FeedbackFollowUpController.shared.hasPendingTerminationPersistence
        }

        let timeout = Self.terminationFlushTimeoutForTesting ?? 2.5
        let deadlineMonotonic = ProcessInfo.processInfo.systemUptime + max(0.05, timeout)
        let settleLock = NSLock()
        var settled = false
        var prefResult = AppearancePreference.SharedPreferenceFlushResult(
            preferencesSaved: !needsPrefFlush,
            historySaved: !needsPrefFlush,
            historyUnreadableOnDisk: false
        )
        var followUpSaved = !needsFollowUpFlush
        var telemetrySaved = !needsTelemetryFlush
        var publicationSaved = !needsPublicationFlush
        var qlRepairSaved = !needsQuickLookRepairFlush
        var errorHistoryClearSaved = !needsErrorHistoryClearFlush
        var materialSpillSaved = !needsMaterialSpillFlush
        var failedSaveRecoveryResult = GeneralFeedbackDraftStore.RecoveryPersistenceFlushResult(
            saved: !needsFailedSaveRecoveryFlush,
            completedFailure: false
        )
        var localStateSaved = !needsLocalStateFlush
        var remainingTasks = (needsPrefFlush ? 1 : 0)
            + (needsFollowUpFlush ? 1 : 0)
            + (needsTelemetryFlush ? 1 : 0)
            + (needsPublicationFlush ? 1 : 0)
            + (needsQuickLookRepairFlush ? 1 : 0)
            + (needsErrorHistoryClearFlush ? 1 : 0)
            + (needsMaterialSpillFlush ? 1 : 0)
            + (needsFailedSaveRecoveryFlush ? 1 : 0)
            + (needsLocalStateFlush ? 1 : 0)
        var outerTimer: DispatchSourceTimer?

        func finalizeDecision() {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            settled = true
            let pResult = prefResult
            var fSaved = followUpSaved
            let tSaved = telemetrySaved
            let pubSaved = publicationSaved
            let repairDone = qlRepairSaved
            let clearDone = errorHistoryClearSaved
            let spillDone = materialSpillSaved
            let recoveryResult = failedSaveRecoveryResult
            let localDone = localStateSaved
            let timer = outerTimer
            outerTimer = nil
            settleLock.unlock()
            timer?.cancel()

            DispatchQueue.main.async {
                func finishReply(_ shouldQuit: Bool) {
                    let deliverReply: (Bool) -> Void = { allow in
                        if let replyHook = Self.terminationReplyHandlerForTesting {
                            replyHook(allow)
                        } else {
                            sender.reply(toApplicationShouldTerminate: allow)
                        }
                    }
                    if shouldQuit {
                        MainActor.assumeIsolated {
                            if AppRelaunchCoordinator.shared.hasPendingConfirmedRelaunch {
                                AppRelaunchCoordinator.shared.launchPendingReplacementAfterConfirmedTermination { launched in
                                    if !launched {
                                        MainActor.assumeIsolated {
                                            if frozeFollowUp {
                                                FeedbackFollowUpController.shared.thawAfterCancelledTermination()
                                            }
                                            FeedbackMaterialWindow.thawAfterCancelledTermination()
                                            GeneralFeedbackDraftStore.shared.thawAfterCancelledTermination()
                                        }
                                    }
                                    deliverReply(launched)
                                }
                            } else {
                                deliverReply(true)
                            }
                        }
                    } else {
                        MainActor.assumeIsolated {
                            AppRelaunchCoordinator.shared.cancelPendingRelaunch()
                            if frozeFollowUp {
                                FeedbackFollowUpController.shared.thawAfterCancelledTermination()
                            }
                            FeedbackMaterialWindow.thawAfterCancelledTermination()
                            GeneralFeedbackDraftStore.shared.thawAfterCancelledTermination()
                        }
                        deliverReply(false)
                    }
                }

                func evaluateAndReply(
                    finalFollowUpSaved: Bool,
                    finalRecoveryResult: GeneralFeedbackDraftStore.RecoveryPersistenceFlushResult,
                    finalPrefResult: AppearancePreference.SharedPreferenceFlushResult = pResult
                ) {
                    let hasUnresolvedSpillFailureOrProbe = (Self.terminationMaterialSpillFlusherForTesting == nil && Self.terminationNeedsFlushOverrideForTesting == nil && Self.terminationNeedsMaterialSpillFlushOverrideForTesting == nil)
                        ? MainActor.assumeIsolated { FeedbackMaterialWindow.hasUnresolvedSpillFailures || FeedbackMaterialWindow.hasOpenWindowsWithPendingSpillProbe }
                        : false
                    let effectiveSpillDone = spillDone && !hasUnresolvedSpillFailureOrProbe
                    let finalRecoverySaved = finalRecoveryResult.saved
                    let pSaved = finalPrefResult.preferencesSaved && localDone
                    let hSaved = finalPrefResult.historySaved
                    if pSaved && hSaved && finalFollowUpSaved && tSaved && pubSaved && finalRecoverySaved && repairDone && clearDone && effectiveSpillDone {
                        finishReply(true)
                        return
                    }
                    let allAuxSaved = tSaved && pubSaved && finalRecoverySaved && repairDone && clearDone && effectiveSpillDone
                    let effectivePrefResult = AppearancePreference.SharedPreferenceFlushResult(
                        preferencesSaved: pSaved,
                        historySaved: hSaved,
                        historyUnreadableOnDisk: finalPrefResult.historyUnreadableOnDisk
                    )
                    if let fullDecider = Self.terminationFailureDeciderFullForTesting {
                        finishReply(fullDecider(effectivePrefResult, finalFollowUpSaved, allAuxSaved))
                        return
                    }
                    if let detailedDecider = Self.terminationFailureDeciderDetailedForTesting {
                        finishReply(detailedDecider(pSaved && hSaved, finalFollowUpSaved, allAuxSaved))
                        return
                    }
                    if let decider = Self.terminationFailureDeciderForTesting {
                        finishReply(decider(pSaved && hSaved, finalFollowUpSaved && allAuxSaved))
                        return
                    }

                    // Name the specific failing subsystem(s) cleanly (separating preferences from
                    // diagnostic history AND separating destination file publication from unsaved
                    // report recovery persistence, Q11-07, R62 H-F09), capture ONE frozen draft
                    // before presenting, and attach shared disclosure + opt-out controls (H10-23, H11-33, H14-25).
                    var failedNames: [String] = []
                    var pendingNamesExcludingCompletedRecovery: [String] = []
                    var failedTags: [String] = []
                    if !pSaved {
                        let name = NSLocalizedString("preferences", comment: "Failed quit subsystem: preferences")
                        failedNames.append(name)
                        pendingNamesExcludingCompletedRecovery.append(name)
                        failedTags.append("preferences")
                    }
                    if !hSaved {
                        let name = NSLocalizedString("diagnostic history", comment: "Failed quit subsystem: diagnostic history")
                        failedNames.append(name)
                        pendingNamesExcludingCompletedRecovery.append(name)
                        failedTags.append("history")
                    }
                    if !finalFollowUpSaved {
                        let name = NSLocalizedString("feedback tracking", comment: "Failed quit subsystem: feedback tracking")
                        failedNames.append(name)
                        pendingNamesExcludingCompletedRecovery.append(name)
                        failedTags.append("followup")
                    }
                    if !tSaved {
                        let name = NSLocalizedString("usage statistics preference", comment: "Failed quit subsystem: usage statistics")
                        failedNames.append(name)
                        pendingNamesExcludingCompletedRecovery.append(name)
                        failedTags.append("telemetry")
                    }
                    if !pubSaved {
                        let name = NSLocalizedString("saved files", comment: "Failed quit subsystem: saved files")
                        failedNames.append(name)
                        pendingNamesExcludingCompletedRecovery.append(name)
                        failedTags.append("publication")
                    }
                    if !finalRecoverySaved {
                        let name = NSLocalizedString("unsaved report recovery", comment: "Failed quit subsystem: unsaved report recovery")
                        failedNames.append(name)
                        if !finalRecoveryResult.completedFailure {
                            pendingNamesExcludingCompletedRecovery.append(name)
                        }
                        failedTags.append("recovery")
                    }
                    if !repairDone {
                        let name = NSLocalizedString("Quick Look repair", comment: "Failed quit subsystem: Quick Look repair")
                        failedNames.append(name)
                        pendingNamesExcludingCompletedRecovery.append(name)
                        failedTags.append("quicklook-repair")
                    }
                    if !clearDone {
                        let name = NSLocalizedString("error history clear", comment: "Failed quit subsystem: error history clear")
                        failedNames.append(name)
                        pendingNamesExcludingCompletedRecovery.append(name)
                        failedTags.append("history-clear")
                    }
                    if !effectiveSpillDone {
                        let name = NSLocalizedString("reproduction materials", comment: "Failed quit subsystem: reproduction materials")
                        failedNames.append(name)
                        pendingNamesExcludingCompletedRecovery.append(name)
                        failedTags.append("material-spill")
                    }
                    let failingSummary = failedNames.joined(separator: ", ")
                    let quitStage: String
                    if failedTags.count > 1 {
                        quitStage = "quit-save-multiple"
                    } else if let only = failedTags.first {
                        quitStage = "quit-save-\(only)"
                    } else {
                        quitStage = "quit-save"
                    }
                    // R42 Host F-10: Capture quit-timeout diagnostics strictly from cached preferences
                    // so a stalled preference store never freezes the termination decision alert.
                    let frozenIncident = ErrorFeedback.capture(.general, reason: .operationFailed, stage: quitStage, useCachedPreferences: true)
                    let frozenDraft = IncidentDraft(frozenIncident)

                    let alert = NSAlert()
                    let willRelaunch = MainActor.assumeIsolated {
                        AppRelaunchCoordinator.shared.hasPendingConfirmedRelaunch
                    }
                    let affirmativeTitle: String
                    let allNonRecoverySaved = pSaved && hSaved && finalFollowUpSaved && tSaved && pubSaved && repairDone && clearDone && effectiveSpillDone
                    // Require ALL non-history subsystems (including pubSaved, finalRecoverySaved, repairDone, clearDone, spillDone) to succeed
                    // before showing the history-only message, and pick quit vs restart wording from actual relaunch state (H14-06, H16-26, R62 H-F09).
                    if pSaved && finalFollowUpSaved && tSaved && pubSaved && finalRecoverySaved && repairDone && clearDone && effectiveSpillDone && !hSaved && finalPrefResult.historyUnreadableOnDisk {
                        alert.messageText = NSLocalizedString("Preferences saved, but diagnostic history could not be updated", comment: "Termination warning when only unreadable history failed")
                        if willRelaunch {
                            alert.informativeText = NSLocalizedString("Your preferences were saved and the existing diagnostic history file was preserved unchanged. You can restart now or report this problem.", comment: "Termination detail when unreadable history preserved with pending relaunch")
                            affirmativeTitle = NSLocalizedString("Restart Now", comment: "Restart now button")
                        } else {
                            alert.informativeText = NSLocalizedString("Your preferences were saved and the existing diagnostic history file was preserved unchanged. You can quit now or report this problem.", comment: "Termination detail when unreadable history preserved during ordinary quit")
                            affirmativeTitle = NSLocalizedString("Quit Anyway", comment: "Quit anyway button")
                        }
                    } else if allNonRecoverySaved && !finalRecoverySaved && finalRecoveryResult.completedFailure {
                        if willRelaunch {
                            alert.messageText = NSLocalizedString("Unsaved report recovery information could not be saved before restarting", comment: "Termination warning title when completed report recovery failure blocks restart")
                            alert.informativeText = NSLocalizedString("Waiting will not resolve this error. Cancel restarting to keep your feedback window open and save a copy of your report, report this problem, or restart now.", comment: "Termination warning detail when completed report recovery failure blocks restart")
                            affirmativeTitle = NSLocalizedString("Restart Now", comment: "Restart now button")
                        } else {
                            alert.messageText = NSLocalizedString("Unsaved report recovery information could not be saved before quitting", comment: "Termination warning title when completed report recovery failure blocks quit")
                            alert.informativeText = NSLocalizedString("Waiting will not resolve this error. Cancel quitting to keep your feedback window open and save a copy of your report, report this problem, or quit anyway.", comment: "Termination warning detail when completed report recovery failure blocks quit")
                            affirmativeTitle = NSLocalizedString("Quit Anyway", comment: "Quit anyway button")
                        }
                    } else if !finalRecoverySaved && finalRecoveryResult.completedFailure && !pendingNamesExcludingCompletedRecovery.isEmpty {
                        let pendingSummary = pendingNamesExcludingCompletedRecovery.joined(separator: ", ")
                        if willRelaunch {
                            alert.messageText = NSLocalizedString("Some changes could not be saved before restarting", comment: "Termination flush warning title during confirmed relaunch")
                            alert.informativeText = String(
                                format: NSLocalizedString("Could not save unsaved report recovery information, and still waiting to save: %@. Cancel restarting to keep your feedback window open and save a copy, report this problem, or restart now without waiting.", comment: "Termination warning body when completed report recovery failure coincides with other pending saves during restart"),
                                pendingSummary
                            )
                            affirmativeTitle = NSLocalizedString("Restart Now", comment: "Restart now button")
                        } else {
                            alert.messageText = NSLocalizedString("Some changes could not be saved before quitting", comment: "Termination flush warning title")
                            alert.informativeText = String(
                                format: NSLocalizedString("Could not save unsaved report recovery information, and still waiting to save: %@. Cancel quitting to keep your feedback window open and save a copy, report this problem, or quit now without waiting.", comment: "Termination warning body when completed report recovery failure coincides with other pending saves during quit"),
                                pendingSummary
                            )
                            affirmativeTitle = NSLocalizedString("Quit Anyway", comment: "Quit anyway button")
                        }
                    } else if willRelaunch {
                        alert.messageText = NSLocalizedString("Some changes could not be saved before restarting", comment: "Termination flush warning title during confirmed relaunch")
                        alert.informativeText = String(
                            format: NSLocalizedString("Still waiting to save: %@. Cancel restarting to keep trying, report this problem, or restart now without waiting.", comment: "Termination flush warning body with subsystem details during confirmed relaunch"),
                            failingSummary
                        )
                        affirmativeTitle = NSLocalizedString("Restart Now", comment: "Restart now button")
                    } else {
                        alert.messageText = NSLocalizedString("Some changes could not be saved before quitting", comment: "Termination flush warning title")
                        alert.informativeText = String(
                            format: NSLocalizedString("Still waiting to save: %@. Cancel quitting to keep trying, report this problem, or quit now without waiting.", comment: "Termination flush warning body with subsystem details"),
                            failingSummary
                        )
                        affirmativeTitle = NSLocalizedString("Quit Anyway", comment: "Quit anyway button")
                    }
                    alert.accessoryView = IncidentFeedbackControls(draft: frozenDraft)
                    alert.addButton(withTitle: NSLocalizedString("Cancel", comment: "Cancel"))
                    alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
                    alert.addButton(withTitle: affirmativeTitle)
                    let response: NSApplication.ModalResponse
                    if let testPresenter = Self.terminationWarningAlertPresenterForTesting {
                        response = testPresenter(alert, frozenIncident)
                    } else if FeedbackPanelStyle.isRunningUnderXCTest {
                        response = .alertFirstButtonReturn
                    } else {
                        response = alert.runModal()
                    }
                    if response == .alertSecondButtonReturn {
                        // Cancel termination first so unsaved preference/opt-out/follow-up edits stay alive (H10-23, H11-33).
                        finishReply(false)
                        ErrorFeedback.report(frozenDraft, failure: { ErrorFeedback.showDraft($0, failed: true) })
                    } else {
                        finishReply(response == .alertThirdButtonReturn)
                    }
                }

                // R62 Q-F03: Recheck pending shared/local preference writes on MainActor before
                // approving quit so edits accepted while an earlier quit flush was in flight are
                // drained within the original deadline or explicitly reported as unsaved.
                func finishWithPreferenceRecheck(
                    finalFollowUpSaved: Bool,
                    finalRecoveryResult: GeneralFeedbackDraftStore.RecoveryPersistenceFlushResult
                ) {
                    let usesRealPreferences = (Self.terminationPrefDetailedFlusherForTesting == nil
                        && Self.terminationPrefFlusherForTesting == nil
                        && Self.terminationNeedsFlushOverrideForTesting == nil)
                    let hasLatePreferences = usesRealPreferences
                        && (AppearancePreference.shared.hasPendingPreferencePlistWrites
                            || AppearancePreference.shared.hasPendingLocalPreferenceWrites)
                    if pResult.preferencesSaved && hasLatePreferences {
                        let remaining = deadlineMonotonic - ProcessInfo.processInfo.systemUptime
                        if remaining <= 0.02 {
                            let failedPref = AppearancePreference.SharedPreferenceFlushResult(
                                preferencesSaved: false,
                                historySaved: pResult.historySaved,
                                historyUnreadableOnDisk: pResult.historyUnreadableOnDisk
                            )
                            evaluateAndReply(
                                finalFollowUpSaved: finalFollowUpSaved,
                                finalRecoveryResult: finalRecoveryResult,
                                finalPrefResult: failedPref
                            )
                        } else {
                            AppearancePreference.shared.flushSharedPreferencesDetailedAsync(timeout: remaining) { latePref in
                                let stillDirty = AppearancePreference.shared.hasPendingPreferencePlistWrites
                                    || AppearancePreference.shared.hasPendingLocalPreferenceWrites
                                let mergedPref = AppearancePreference.SharedPreferenceFlushResult(
                                    preferencesSaved: latePref.preferencesSaved && !stillDirty,
                                    historySaved: pResult.historySaved && latePref.historySaved,
                                    historyUnreadableOnDisk: latePref.historyUnreadableOnDisk
                                )
                                evaluateAndReply(
                                    finalFollowUpSaved: finalFollowUpSaved,
                                    finalRecoveryResult: finalRecoveryResult,
                                    finalPrefResult: mergedPref
                                )
                            }
                        }
                        return
                    }
                    evaluateAndReply(
                        finalFollowUpSaved: finalFollowUpSaved,
                        finalRecoveryResult: finalRecoveryResult,
                        finalPrefResult: pResult
                    )
                }

                // Recheck BOTH follow-up persistence AND late-arriving failed-report recovery spills
                // (e.g., a destination write that failed during quit deferral and handed off to
                // `failedSaveSpillIOQueue`) within the same remaining deadline before approving exit (H12-12, H25-13, R62 H-F09).
                func finishWithRecoveryCheck(finalFollowUpSaved: Bool) {
                    let hasLateRecovery = (Self.terminationNeedsFlushOverrideForTesting == nil
                        && Self.terminationFailedSaveRecoveryFlusherForTesting == nil
                        && Self.terminationNeedsFailedSaveRecoveryFlushOverrideForTesting == nil)
                        && GeneralFeedbackDraftStore.shared.hasPendingRecoveryPersistence
                    if recoveryResult.saved && hasLateRecovery {
                        let remaining = deadlineMonotonic - ProcessInfo.processInfo.systemUptime
                        if remaining <= 0.02 {
                            let lateRes = GeneralFeedbackDraftStore.RecoveryPersistenceFlushResult(
                                saved: false,
                                completedFailure: GeneralFeedbackDraftStore.shared.hasCompletedRecoveryPersistenceFailure
                            )
                            finishWithPreferenceRecheck(finalFollowUpSaved: finalFollowUpSaved, finalRecoveryResult: lateRes)
                        } else {
                            GeneralFeedbackDraftStore.shared.waitForPendingRecoveryPersistenceDetailedAsync(timeout: remaining) { lateRes in
                                finishWithPreferenceRecheck(finalFollowUpSaved: finalFollowUpSaved, finalRecoveryResult: lateRes)
                            }
                        }
                        return
                    }
                    finishWithPreferenceRecheck(finalFollowUpSaved: finalFollowUpSaved, finalRecoveryResult: recoveryResult)
                }

                let hasUnflushedFollowUp = (Self.terminationFollowUpFlusherForTesting == nil && Self.terminationNeedsFlushOverrideForTesting == nil)
                    ? MainActor.assumeIsolated { FeedbackFollowUpController.shared.hasPendingTerminationPersistence }
                    : false
                if fSaved && hasUnflushedFollowUp {
                    let remaining = deadlineMonotonic - ProcessInfo.processInfo.systemUptime
                    if remaining <= 0.02 {
                        fSaved = false
                        finishWithRecoveryCheck(finalFollowUpSaved: false)
                    } else {
                        MainActor.assumeIsolated {
                            FeedbackFollowUpController.shared.flushPendingPersistenceForTermination(
                                timeout: remaining,
                                thawOnFinish: false
                            ) { lateOK in
                                finishWithRecoveryCheck(finalFollowUpSaved: lateOK)
                            }
                        }
                    }
                    return
                }
                finishWithRecoveryCheck(finalFollowUpSaved: fSaved)
            }
        }

        if remainingTasks == 0 {
            finalizeDecision()
            return .terminateLater
        }

        // Single outer deadline covering preferences, history, follow-up, AND telemetry opt-out writes (H10-03, H10-19).
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + max(0.05, timeout))
        timer.setEventHandler { finalizeDecision() }
        settleLock.lock()
        outerTimer = timer
        settleLock.unlock()
        timer.resume()

        func completeSubtask(_ update: () -> Void) {
            settleLock.lock()
            guard !settled else { settleLock.unlock(); return }
            update()
            remainingTasks -= 1
            let done = (remainingTasks <= 0)
            settleLock.unlock()
            if done { finalizeDecision() }
        }

        if needsPrefFlush {
            if let detailedFlush = Self.terminationPrefDetailedFlusherForTesting {
                detailedFlush(timeout) { res in
                    completeSubtask { prefResult = res }
                }
            } else if let legacyFlush = Self.terminationPrefFlusherForTesting {
                legacyFlush(timeout) { ok in
                    completeSubtask {
                        prefResult = AppearancePreference.SharedPreferenceFlushResult(
                            preferencesSaved: ok,
                            historySaved: ok,
                            historyUnreadableOnDisk: false
                        )
                    }
                }
            } else {
                AppearancePreference.shared.flushSharedPreferencesDetailedAsync(timeout: timeout) { res in
                    completeSubtask { prefResult = res }
                }
            }
        }
        if needsFollowUpFlush {
            let flush = Self.terminationFollowUpFlusherForTesting ?? { t, cb in
                MainActor.assumeIsolated {
                    FeedbackFollowUpController.shared.flushPendingPersistenceForTermination(timeout: t, thawOnFinish: false, completion: cb)
                }
            }
            flush(timeout) { ok in
                completeSubtask { followUpSaved = ok }
            }
        }
        if needsTelemetryFlush {
            let flush = Self.terminationTelemetryFlusherForTesting ?? { t, cb in
                UsageTelemetry.shared.flushPendingPreferenceWritesAsync(forBatchID: capturedTelemetryBatchID, timeout: t, completion: cb)
            }
            flush(timeout) { ok in
                completeSubtask { telemetrySaved = ok }
            }
        }
        if needsPublicationFlush {
            let flush = Self.terminationPublicationFlusherForTesting ?? { t, cb in
                DestinationPublicationQueue.shared.flushPendingWritesAsync(timeout: t, completion: cb)
            }
            flush(timeout) { ok in
                completeSubtask { publicationSaved = ok }
            }
        }
        if needsQuickLookRepairFlush {
            let flush = Self.terminationQuickLookRepairFlusherForTesting ?? { t, cb in
                QuickLookRepairController.shared.waitForPendingRepairAsync(timeout: t, completion: cb)
            }
            flush(timeout) { ok in
                completeSubtask { qlRepairSaved = ok }
            }
        }
        if needsErrorHistoryClearFlush {
            let flush = Self.terminationErrorHistoryClearFlusherForTesting ?? { t, cb in
                ErrorFeedback.store.waitForPendingClearsAsync(timeout: t, completion: cb)
            }
            flush(timeout) { ok in
                completeSubtask { errorHistoryClearSaved = ok }
            }
        }
        if needsMaterialSpillFlush {
            let flush = Self.terminationMaterialSpillFlusherForTesting ?? { t, cb in
                FeedbackMaterialWindow.waitForPendingSpillSavesAsync(forBatchID: capturedMaterialSpillBatchID, timeout: t, completion: cb)
            }
            flush(timeout) { ok in
                completeSubtask { materialSpillSaved = ok }
            }
        }
        if needsFailedSaveRecoveryFlush {
            let flush = Self.terminationFailedSaveRecoveryFlusherForTesting ?? { t, cb in
                GeneralFeedbackDraftStore.shared.waitForPendingRecoveryPersistenceDetailedAsync(timeout: t, completion: cb)
            }
            flush(timeout) { res in
                completeSubtask { failedSaveRecoveryResult = res }
            }
        }
        if needsLocalStateFlush {
            let flush: (TimeInterval, @escaping (Bool) -> Void) -> Void = Self.terminationLocalStateFlusherForTesting ?? { t, cb in
                let groupLock = NSLock()
                var pending = 4
                var allOK = true
                func done(_ ok: Bool) {
                    groupLock.lock()
                    if !ok { allOK = false }
                    pending -= 1
                    let finished = (pending == 0)
                    let result = allOK
                    groupLock.unlock()
                    if finished { cb(result) }
                }
                StarReminderStore.shared.waitForPendingPersistenceAsync(timeout: t, completion: done)
                RecentDocumentHistory.shared.waitForPendingPersistenceAsync(timeout: t, completion: done)
                TabMRUSwitching.waitForPendingPersistenceAsync(timeout: t, completion: done)
                ReadingJourneyStore.shared.waitForPendingPersistenceAsync(timeout: t, completion: done)
            }
            flush(timeout) { ok in
                completeSubtask { localStateSaved = ok }
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Bounded asynchronous persistence now runs in `applicationShouldTerminate(_:)` so quit
        // never deadlocks on an unbounded interprocess `flock` (H9-16, H9-30).
    }
}

private struct DocumentViewModeContext: NSViewRepresentable {
    let isSource: Bool
    let toggle: () -> Void
    let selectSource: () -> Void

    final class ContextView: NSView {
        var isSource: Bool = false
        var toggle: () -> Void = {}
        var selectSource: () -> Void = {}

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refresh()
        }

        func refresh() {
            guard let window else { return }
            let currentIsSource = isSource
            let currentToggle = toggle
            let currentSelectSource = selectSource
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                DocumentViewModeSelection.shared.register(
                    isSource: currentIsSource,
                    toggle: currentToggle,
                    selectSource: currentSelectSource,
                    for: window
                )
            }
        }
    }

    func makeNSView(context: Context) -> ContextView {
        let view = ContextView()
        view.isSource = isSource
        view.toggle = toggle
        view.selectSource = selectSource
        return view
    }

    func updateNSView(_ view: ContextView, context: Context) {
        view.isSource = isSource
        view.toggle = toggle
        view.selectSource = selectSource
        view.refresh()
    }
}

private struct ViewModeCommandButton: View {
    @ObservedObject private var selection = DocumentViewModeSelection.shared

    var body: some View {
        Button(action: {
            selection.toggleActiveWindow()
        }) {
            Text(selection.isSourceMode == true
                 ? NSLocalizedString("Show Preview", comment: "Show preview menu item")
                 : NSLocalizedString("Show Source", comment: "Show source menu item"))
        }
        .keyboardShortcut("m", modifiers: [.command, .shift])
        .disabled(selection.isSourceMode == nil)
    }
}

@MainActor
private final class ErrorHistoryMenuState: ObservableObject {
    static let shared = ErrorHistoryMenuState()
    @Published private(set) var hasReviewableIncident: Bool = ErrorFeedback.hasReviewableIncident
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: ErrorFeedback.historyDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hasReviewableIncident = ErrorFeedback.hasReviewableIncident
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

private final class WeakHostWindowBox {
    weak var window: NSWindow?
}

struct MarkdownApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @ObservedObject var preference = AppearancePreference.shared
    @ObservedObject private var readingJourney=ReadingJourneyStore.shared
    @ObservedObject private var feedbackFollowUp = FeedbackFollowUpController.shared
    @ObservedObject private var quickLookSelfTest = QuickLookSelfTest.shared
    @ObservedObject private var errorHistory = ErrorHistoryMenuState.shared
    @ObservedObject private var documentPathSelection = DocumentPathSelection.shared

    var body: some Scene {
        WindowGroup {
            WelcomeView()
        }
        .windowStyle(.titleBar)

        DocumentGroup(newDocument: MarkdownDocument()) { file in
            DocumentPreviewScene(file: file, preference: preference)
        }
        .commands {
            DocumentPathCommands()
            RecentDocumentCommands()
            CommandGroup(after: .saveItem) {
                Button(action: {
                    guard let target = DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                    NotificationCenter.default.post(name: .reloadFile, object: target)
                }) {
                    Text(NSLocalizedString("Reload File", comment: "Reload file menu item"))
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(documentPathSelection.url?.isFileURL != true)
                Button(action: {
                    guard let target = DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                    NotificationCenter.default.post(name: .openInExternalEditor, object: target)
                }) {
                    Text(NSLocalizedString("Open in External Editor", comment: "Open in external editor menu item"))
                }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(documentPathSelection.url?.isFileURL != true)
                Divider()
                Button(action: {
                    guard let target = DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                    NotificationCenter.default.post(name: .exportHTML, object: target)
                }) {
                    Text(NSLocalizedString("Export as HTML…", comment: "Export HTML menu item"))
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!documentPathSelection.hasActiveDocumentWindow)
                
                Button(action: {
                    guard let target = DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                    NotificationCenter.default.post(name: .exportPDF, object: target)
                }) {
                    Text(NSLocalizedString("Export as PDF…", comment: "Export PDF menu item"))
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!documentPathSelection.hasActiveDocumentWindow)
            }
            
            CommandGroup(after: .appInfo) {
                if let updater = appDelegate.updaterController {
                    CheckForUpdatesView(updaterController: updater)
                }
            }

            CommandGroup(after: .textEditing) {
                Divider()
                Button(action: {
                    guard let target = DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                    NotificationCenter.default.post(name: .toggleSearch, object: target)
                }) {
                    Text(NSLocalizedString("Find...", comment: "Search menu item"))
                }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(!documentPathSelection.hasActiveDocumentWindow)
            }

            CommandGroup(replacing: .help) {
                Button(NSLocalizedString("FluxMarkdown Help", comment: "Help menu item")) {
                    Self.openExternalURL("https://github.com/xykong/flux-markdown/blob/master/docs/user/HELP.md")
                }
                .keyboardShortcut("?", modifiers: [.command])
                
                Divider()
                
                Button(NSLocalizedString("README", comment: "README menu item")) {
                    Self.openExternalURL("https://github.com/xykong/flux-markdown#readme")
                }
                
                Button(NSLocalizedString("Repair Quick Look…", comment: "QuickLook recovery menu")) {
                    QuickLookRepairController.shared.show()
                }
                Button(NSLocalizedString("Report an Issue", comment: "Report issue menu item")) {
                    FeedbackWindowController.shared.show()
                }
                Button(ErrorFeedback.text("Review Last Error…")) { ErrorFeedback.showLatest() }
                    .disabled(!errorHistory.hasReviewableIncident)
                Button(ErrorFeedback.text("Clear Error History")) { Self.clearErrorHistoryWithRecovery() }
                Button(NSLocalizedString("Suggest a Feature…", comment: "Feature feedback menu")) {
                    if !NSWorkspace.shared.open(FeedbackIssueLink.feature) {
                        FeedbackWindowController.shared.showFeatureFallback()
                    }
                }
                
                Divider()
                
                Button(ErrorFeedback.text("My Feedback") + (feedbackFollowUp.unreadCount > 0 ? " (\(feedbackFollowUp.unreadCount))" : "")) { feedbackFollowUp.show() }

                Button(NSLocalizedString("Test Quick Look", comment: "QuickLook self-test")) { quickLookSelfTest.show() }
                    .disabled(quickLookSelfTest.isRunning)

                Button(action: GitHubStar.showRepository) {
                    Label(NSLocalizedString("Star on GitHub", comment: "Support project"), systemImage: "star")
                }

                Button(NSLocalizedString("Release Notes", comment: "Release notes menu item")) {
                    Self.openExternalURL("https://github.com/xykong/flux-markdown/releases")
                }
            }
            CommandGroup(after: .toolbar) {
                Button(NSLocalizedString("Back", comment: "Reading navigation")) {
                    guard let target = DocumentPathSelection.shared.resolveUniqueFileBackedDocumentTargetWindow() else { return }
                    NotificationCenter.default.post(name: Notification.Name("FluxMarkdown.readingBack"), object: target)
                }
                .keyboardShortcut("[")
                .disabled(!(readingJourney.canBack && documentPathSelection.hasActiveFileBackedDocumentWindow))
                Button(NSLocalizedString("Forward", comment: "Reading navigation")) {
                    guard let target = DocumentPathSelection.shared.resolveUniqueFileBackedDocumentTargetWindow() else { return }
                    NotificationCenter.default.post(name: Notification.Name("FluxMarkdown.readingForward"), object: target)
                }
                .keyboardShortcut("]")
                .disabled(!(readingJourney.canForward && documentPathSelection.hasActiveFileBackedDocumentWindow))
                Divider()

                ViewModeCommandButton()

                ForEach(NativeMagnifyingWebView.ZoomKeyAction.menuOrder, id: \.self) { action in
                    Button(NSLocalizedString(action.menuTitleKey, comment: "Zoom menu item")) {
                        // H-25: Resolve one unified document target window across Zoom In, Zoom Out,
                        // and Reset Zoom and post it explicitly so all three agree on the recipient.
                        guard let target = DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                        action.postNotification(target: target)
                    }
                    .keyboardShortcut(KeyEquivalent(action.shortcutCharacter), modifiers: .command)
                    .disabled(!documentPathSelection.hasActiveDocumentWindow)
                }

                Divider()

                Menu(NSLocalizedString("Appearance", comment: "Appearance submenu")) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Button(action: {
                            preference.setAppearance(mode, source: .toolbar)
                        }) {
                            HStack {
                                Text(mode.displayName)
                                if preference.currentMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        }

        Settings {
            SettingsView()
        }
    }

    private static func openExternalURL(_ rawURL: String) {
        guard let url = URL(string: rawURL) else { return }
        if !NSWorkspace.shared.open(url) {
            let incident = ErrorFeedback.capture(.browser, useCachedPreferences: true)
            ErrorFeedback.present(incident, recoveryTitle: "Copy Link", recovery: {
                SafePasteboard.copyLinkWithAlertFallback(url.absoluteString)
            })
        }
    }

    /// Clears error history asynchronously off the main thread and surfaces a safe Retry / Report
    /// alert without blocking UI input on disk locks or recording a new incident into the history
    /// store being cleared when disk persistence fails (H10-22, Q12-10).
    static func clearErrorHistoryWithRecovery(
        clearAction: (() -> Bool)? = nil,
        clearActionAsync: ((@escaping (Bool) -> Void) -> Void)? = nil,
        presentAlert: ((NSAlert) -> NSApplication.ModalResponse)? = nil,
        reportIncident: ((IncidentDraft) -> Void)? = nil
    ) {
        clearErrorHistoryWithRecovery(
            clearAction: clearAction,
            clearActionAsync: clearActionAsync,
            presentAlert: presentAlert,
            reportIncident: reportIncident,
            existingDraft: nil
        )
    }

    /// F-08: Carries the same recovery `IncidentDraft` across Try Again retries so user notes
    /// edited in Review Feedback and explicit `Include diagnostics` opt-out choices are preserved.
    private static func clearErrorHistoryWithRecovery(
        clearAction: (() -> Bool)?,
        clearActionAsync: ((@escaping (Bool) -> Void) -> Void)?,
        presentAlert: ((NSAlert) -> NSApplication.ModalResponse)?,
        reportIncident: ((IncidentDraft) -> Void)?,
        existingDraft: IncidentDraft?
    ) {
        let handleResult: (Bool) -> Void = { cleared in
            guard !cleared else { return }
            let draft: IncidentDraft
            if let existingDraft {
                draft = existingDraft
            } else {
                let incident = ErrorIncident(
                    kind: .general,
                    source: .app,
                    phase: .failed,
                    environment: DiagnosticEnvironment.cachedOrFastSnapshot(languagePreference: ErrorFeedback.preferenceProvider().cachedUILanguage),
                    settings: DiagnosticSettings.sanitize(ErrorFeedback.preferenceProvider().cachedDiagnosticSettings),
                    stage: "history-clear"
                )
                draft = IncidentDraft(incident)
            }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = NSLocalizedString("Could Not Clear Error History", comment: "Clear error history failure title")
            alert.informativeText = NSLocalizedString("Previous error records could not be removed from disk and were kept in place. Check disk permissions and try again.", comment: "Clear error history failure body")
            // Bind shared disclosure, diagnostic opt-out, and Review Feedback controls to the same frozen draft (H11-33, F-08).
            alert.accessoryView = IncidentFeedbackControls(draft: draft)
            alert.addButton(withTitle: NSLocalizedString("Try Again", comment: "Retry button"))
            alert.addButton(withTitle: ErrorFeedback.text("Report This Problem"))
            alert.addButton(withTitle: NSLocalizedString("Close", comment: "Close button"))
            let response = presentAlert?(alert) ?? alert.runModal()
            if response == .alertFirstButtonReturn {
                clearErrorHistoryWithRecovery(
                    clearAction: clearAction,
                    clearActionAsync: clearActionAsync,
                    presentAlert: presentAlert,
                    reportIncident: reportIncident,
                    existingDraft: draft
                )
            } else if response == .alertSecondButtonReturn {
                if let reportIncident {
                    reportIncident(draft)
                } else {
                    ErrorFeedback.report(draft, failure: { ErrorFeedback.showDraft($0, failed: true) })
                }
            }
        }

        if let clearAction {
            handleResult(clearAction())
        } else if let clearActionAsync {
            clearActionAsync { ok in
                if Thread.isMainThread {
                    handleResult(ok)
                } else {
                    DispatchQueue.main.async { handleResult(ok) }
                }
            }
        } else {
            ErrorFeedback.clearHistoryAsync { ok in
                handleResult(ok)
            }
        }
    }
}

private struct DocumentPreviewScene: View {
    let file: FileDocumentConfiguration<MarkdownDocument>
    @ObservedObject var preference: AppearancePreference
    @State private var viewMode: ViewMode = .preview
    @StateObject private var starReminder = StarReminderSession()
    @State private var toolbarToast: ToolbarToastState?
    @State private var nativeToolbarTrailingInset: CGFloat = 10
    @State private var trackedFileURL: URL?
    @State private var hostWindowBox = WeakHostWindowBox()

    private let initialContentSize: CGSize
    private let reloadSuccessToastMessage = NSLocalizedString("Document reloaded", comment: "Reload success toast")
    private let reloadFailureToastMessage = NSLocalizedString("Reload failed", comment: "Reload failure toast")
    private let resetZoomToastMessage = NSLocalizedString("Zoom reset", comment: "Reset zoom toast")

    init(file: FileDocumentConfiguration<MarkdownDocument>, preference: AppearancePreference) {
        self.file = file
        self.preference = preference
        let savedFrame = preference.hostWindowFrame
        self.initialContentSize = WindowAccessor.initialDocumentContentSize(savedFrame: savedFrame)
    }

    private var nativeToolbarWidth: Int {
        // 8 buttons (with Reveal in Finder + Reload File) = 8*30 + 7*8 = 296pt;
        // 6 buttons (untitled document without file URL, H10-09) = 6*30 + 5*8 = 220pt.
        let hasFile = file.fileURL?.isFileURL == true
        let count = hasFile ? 8 : 6
        return count * 30 + (count - 1) * 8
    }

    var body: some View {
        // H-07: Derive ONE non-blocking cached render-preferences snapshot per scene update
        // so rendering and activation never issue synchronous `stat`/plist reads on the main thread.
        let renderPrefs = preference.cachedRenderPreferencesSnapshot()
        VStack(spacing: 0) {
        ZStack(alignment: .topTrailing) {
            MarkdownWebView(
                content: file.document.effectiveText,
                isTruncated: file.document.effectiveIsTruncated,
                fileURL: file.fileURL,
                appearanceMode: renderPrefs.appearanceMode,
                viewMode: viewMode,
                baseFontSize: renderPrefs.baseFontSize,
                enableMermaid: renderPrefs.enableMermaid,
                enableKatex: renderPrefs.enableKatex,
                enableEmoji: renderPrefs.enableEmoji,
                enableTypst: renderPrefs.enableTypst,
                codeHighlightTheme: renderPrefs.codeHighlightTheme,
                collapseBlockquotesByDefault: renderPrefs.collapseBlockquotesByDefault,
                showLineNumbers: renderPrefs.showLineNumbers,
                showCopyButtons: renderPrefs.showCopyButtons,
                defaultCopyFormat: renderPrefs.defaultCopyFormat,
                contentsSide: renderPrefs.contentsSide,
                nativeToolbarWidth: nativeToolbarWidth,
                starReminder: starReminder,
                onDiskReload: { text, isTruncated, originalData in
                    file.document.recordDiskReload(text: text, isTruncated: isTruncated, originalData: originalData)
                },
                onReadingToolsTrailingInsetChanged: { inset in
                    // H29-20: Bind toolbar trailing inset directly to this scene's MarkdownWebView
                    // so two untitled windows (both `fileURL == nil`) or two windows showing the
                    // same URL never leak toolbar padding across scenes!
                    if nativeToolbarTrailingInset != inset {
                        nativeToolbarTrailingInset = inset
                    }
                }
            )

            if let version = DisplayVersion.text(in: .main) {
                Text("v\(version)")
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundColor(Color.secondary.opacity(0.5))
                    .padding(.top, 48)
                    .padding(.trailing, 72)
            }

            HStack(spacing: 8) {
                if let fileURL = file.fileURL, fileURL.isFileURL {
                    CircularToolbarIconButton(
                        systemName: "folder",
                        foregroundColor: Color(NSColor.labelColor),
                        helpText: NSLocalizedString("Reveal in Finder (⌥⌘R)", comment: "Reveal in Finder tooltip"),
                        appearance: renderPrefs.appearanceMode.nsAppearance
                    ) {
                        DocumentFinderReveal.revealWithFeedback(fileURL)
                    }

                    CircularToolbarIconButton(
                        systemName: "arrow.clockwise",
                        foregroundColor: Color(NSColor.labelColor),
                        helpText: NSLocalizedString("Reload File (⌘R)", comment: "Reload file tooltip"),
                        appearance: renderPrefs.appearanceMode.nsAppearance
                    ) {
                        guard let target = hostWindowBox.window ?? DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                        NotificationCenter.default.post(name: .reloadFile, object: target)
                    }
                }

                CircularToolbarIconButton(
                    systemName: "textformat.size.smaller",
                    foregroundColor: Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Zoom Out", comment: "Zoom out tooltip"),
                    appearance: renderPrefs.appearanceMode.nsAppearance
                ) {
                    guard let target = hostWindowBox.window ?? DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                    NativeMagnifyingWebView.ZoomKeyAction.zoomOut.postNotification(target: target)
                }

                CircularToolbarIconButton(
                    systemName: "arrow.uturn.backward",
                    foregroundColor: Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Reset Zoom (⌘0)", comment: "Reset zoom tooltip"),
                    appearance: renderPrefs.appearanceMode.nsAppearance
                ) {
                    guard let target = hostWindowBox.window ?? DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                    NativeMagnifyingWebView.ZoomKeyAction.reset.postNotification(target: target)
                }

                CircularToolbarIconButton(
                    systemName: "textformat.size.larger",
                    foregroundColor: Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Zoom In", comment: "Zoom in tooltip"),
                    appearance: renderPrefs.appearanceMode.nsAppearance
                ) {
                    guard let target = hostWindowBox.window ?? DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                    NativeMagnifyingWebView.ZoomKeyAction.zoomIn.postNotification(target: target)
                }

                CircularToolbarIconButton(
                    systemName: "questionmark.circle",
                    foregroundColor: Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Show Help", comment: "Show help tooltip"),
                    appearance: renderPrefs.appearanceMode.nsAppearance
                ) {
                    guard let target = hostWindowBox.window ?? DocumentPathSelection.shared.resolveUniqueCommandTargetWindow() else { return }
                    NotificationCenter.default.post(name: .toggleHelp, object: target)
                }

                CircularToolbarIconButton(
                    systemName: viewMode == .source ? "eye.fill" : "doc.text.fill",
                    foregroundColor: viewMode == .source ? .blue : Color(NSColor.labelColor),
                    helpText: viewMode == .source
                        ? NSLocalizedString("Show Preview", comment: "Show preview tooltip")
                        : NSLocalizedString("Show Source", comment: "Show source tooltip"),
                    appearance: renderPrefs.appearanceMode.nsAppearance
                ) {
                    viewMode = (viewMode == .preview) ? .source : .preview
                }

                CircularToolbarIconButton(
                    systemName: renderPrefs.appearanceMode == .light ? "sun.max.fill" : renderPrefs.appearanceMode == .dark ? "moon.fill" : "circle.lefthalf.filled",
                    foregroundColor: renderPrefs.appearanceMode == .light ? .yellow : Color(NSColor.labelColor),
                    helpText: NSLocalizedString("Toggle Theme (System / Light / Dark)", comment: "Theme toggle tooltip"),
                    appearance: renderPrefs.appearanceMode.nsAppearance
                ) {
                    switch renderPrefs.appearanceMode {
                    case .system: preference.setAppearance(.light, source: .toolbar)
                    case .light:  preference.setAppearance(.dark, source: .toolbar)
                    case .dark:   preference.setAppearance(.system, source: .toolbar)
                    }
                }
            }
            .padding(.top, 10)
            .padding(.trailing, nativeToolbarTrailingInset)

            ToolbarFeedbackToastHost(toast: toolbarToast)
                .allowsHitTesting(false)
                .zIndex(3)
        }
        // Match the renderer's physical right-edge reservation in every language.
        .environment(\.layoutDirection, .leftToRight)
        StarReminderCard(session: starReminder)
            .preferredColorScheme(renderPrefs.appearanceMode == .system ? nil : (renderPrefs.appearanceMode == .dark ? .dark : .light))
        }
        .onDisappear { starReminder.invalidate() }
        .onChange(of: file.fileURL) { url in
            let previousURL = trackedFileURL
            trackedFileURL = url
            RecentDocumentHistory.shared.recordMountedDocumentURLChange(from: previousURL, to: url)
            let isActive = hostWindowBox.window.map { $0.isKeyWindow || $0.isMainWindow }
                ?? (url != nil && NSDocumentController.shared.currentDocument?.fileURL == url)
            UpdateRestorationManager.shared.handleMountedDocumentURLChange(
                from: previousURL,
                to: url,
                isActiveWindow: isActive
            )
        }
        .onAppear {
            trackedFileURL = file.fileURL
            if let fileURL = file.fileURL,
               RecentDocumentOpenSequencer.shared.shouldRecordSceneAppearance(for: fileURL, window: hostWindowBox.window) {
                RecentDocumentHistory.shared.record(fileURL)
                UpdateRestorationManager.shared.saveLastOpenedFile(url: fileURL)
            }
        }
        .frame(
            minWidth: WindowAccessor.minimumRestorableWindowSize.width,
            idealWidth: initialContentSize.width,
            maxWidth: .infinity,
            minHeight: WindowAccessor.minimumRestorableWindowSize.height,
            idealHeight: initialContentSize.height,
            maxHeight: .infinity
        )
        .environmentObject(preference)
        .background(DocumentPathContext(url: file.fileURL))
        .background(WindowAccessor(fileURL: file.fileURL, onWindowAttached: { window in
            hostWindowBox.window = window
        }))
        .background(ToolbarFeedbackObserver { result in
            switch result {
            case .reloadSuccess:
                showToolbarToast(reloadSuccessToastMessage)
            case .reloadFailure:
                showToolbarToast(reloadFailureToastMessage)
            case .resetZoom:
                showToolbarToast(resetZoomToastMessage)
            }
        })
        .background(DocumentViewModeContext(
            isSource: viewMode == .source,
            toggle: { viewMode = (viewMode == .preview) ? .source : .preview },
            selectSource: { viewMode = .source }
        ))
        .interfaceLayoutDirection(for: renderPrefs.uiLanguage)
    }

    private func showToolbarToast(_ message: String) {
        os_log("Toolbar feedback toast requested: %{public}@", log: OSLog(subsystem: "com.markdownquicklook.app", category: "Toolbar"), type: .debug, message)
        let id = UUID()
        let toast = ToolbarToastState(id: id, message: message)

        withAnimation(.easeOut(duration: 0.16)) {
            toolbarToast = toast
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation(.easeIn(duration: 0.18)) {
                if toolbarToast?.id == id {
                    toolbarToast = nil
                }
            }
        }
    }
}

private struct ToolbarToastState: Equatable {
    let id: UUID
    let message: String
}

private struct ToolbarFeedbackToastHost: NSViewRepresentable {
    let toast: ToolbarToastState?

    func makeNSView(context: Context) -> ToolbarFeedbackToastHostView {
        ToolbarFeedbackToastHostView()
    }

    func updateNSView(_ nsView: ToolbarFeedbackToastHostView, context: Context) {
        nsView.update(toast: toast)
    }
}

private final class ToolbarFeedbackToastHostView: NSView {
    private var currentToastID: UUID?
    private weak var toastView: NSView?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(toast: ToolbarToastState?) {
        guard let toast else {
            removeToast()
            return
        }

        guard currentToastID != toast.id else { return }
        showToast(message: toast.message, id: toast.id)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeToast()
        }
    }

    private func showToast(message: String, id: UUID) {
        removeToast()
        currentToastID = id

        let toastContainer = ToolbarToastContainerView()
        toastContainer.setAccessibilityElement(true)
        toastContainer.setAccessibilityLabel(message)

        let messageLabel = NSTextField(labelWithString: message)
        messageLabel.font = .systemFont(ofSize: 13, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        toastContainer.addSubview(messageLabel)
        addSubview(toastContainer)

        NSLayoutConstraint.activate([
            toastContainer.topAnchor.constraint(equalTo: topAnchor, constant: 52),
            toastContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            messageLabel.topAnchor.constraint(equalTo: toastContainer.topAnchor, constant: 8),
            messageLabel.bottomAnchor.constraint(equalTo: toastContainer.bottomAnchor, constant: -8),
            messageLabel.leadingAnchor.constraint(equalTo: toastContainer.leadingAnchor, constant: 14),
            messageLabel.trailingAnchor.constraint(equalTo: toastContainer.trailingAnchor, constant: -14)
        ])

        toastContainer.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            toastContainer.animator().alphaValue = 1
        }

        toastView = toastContainer
    }

    private func removeToast() {
        toastView?.removeFromSuperview()
        toastView = nil
        currentToastID = nil
    }

    private final class ToolbarToastContainerView: NSView {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            configure()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            configure()
        }

        private func configure() {
            wantsLayer = true
            translatesAutoresizingMaskIntoConstraints = false
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        override func layout() {
            super.layout()
            applyToastStyle()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyToastStyle()
        }

        private func applyToastStyle() {
            guard let layer else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)

            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2

            layer.masksToBounds = false
            layer.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.97).cgColor
            layer.cornerRadius = 12
            layer.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
            layer.borderWidth = 1 / scale
            layer.shadowColor = NSColor.black.withAlphaComponent(0.18).cgColor
            layer.shadowOpacity = 1
            layer.shadowRadius = 10
            layer.shadowOffset = NSSize(width: 0, height: -4)
            layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 12, cornerHeight: 12, transform: nil)

            CATransaction.commit()
        }
    }

}

private struct ToolbarFeedbackObserver: NSViewRepresentable {
    let onResult: (ToolbarFeedbackResult) -> Void

    func makeNSView(context: Context) -> WindowObservingToolbarFeedbackView {
        let view = WindowObservingToolbarFeedbackView()
        view.onWindowAttach = { window in
            context.coordinator.router.monitor(window: window)
        }
        return view
    }

    func updateNSView(_ nsView: WindowObservingToolbarFeedbackView, context: Context) {
        context.coordinator.router.onResult = onResult
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onResult: onResult)
    }

    final class Coordinator: NSObject {
        let router: ToolbarFeedbackNotificationRouter

        init(onResult: @escaping (ToolbarFeedbackResult) -> Void) {
            router = ToolbarFeedbackNotificationRouter(onResult: onResult)
        }
    }
}

private final class WindowObservingToolbarFeedbackView: NSView {
    var onWindowAttach: ((NSWindow) -> Void)?
    private weak var attachedWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, attachedWindow !== window else { return }
        attachedWindow = window
        onWindowAttach?(window)
    }
}

struct CheckForUpdatesView: View {
    @ObservedObject var updaterController: AppUpdaterController

    var body: some View {
        Button(NSLocalizedString("Check for Updates...", comment: "Check for updates menu item")) {
            os_log("Triggering manual update check", log: OSLog(subsystem: "com.markdownquicklook.app", category: "Updater"), type: .info)
            updaterController.checkForUpdates()
        }
        .disabled(!updaterController.canCheckForUpdates)
        .keyboardShortcut("u", modifiers: [.command])
        Divider()
    }
}
