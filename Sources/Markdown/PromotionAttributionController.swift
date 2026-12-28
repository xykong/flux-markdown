import AppKit

/// Host-only user confirmation. A claim never records a document open or reading time.
final class PromotionAttributionController {
    static let shared = PromotionAttributionController()
    private var generation = UUID()
    private weak var confirmation: NSAlert?
    private var observer: NSObjectProtocol?
    private var distributedObserver: NSObjectProtocol?
    /// R51 Host F-03: Construct `PromotionClaimClient` only when actually redeeming a confirmed
    /// claim so `cancel()` on the first URL or settings change is strictly side-effect-free on main.
    private var activeClient: PromotionClaimClient?
    internal var hasInitializedClientForTesting: Bool { activeClient != nil }
    private func cancelActiveClient() {
        activeClient?.cancel()
    }
    private func ensureClient() -> PromotionClaimClient {
        if let existing = activeClient { return existing }
        let created = PromotionClaimClient(
            installation: Self.currentInstallation,
            availabilityLookup: { UsageTelemetry.shared.availabilityState },
            finalAvailabilityLookup: { UsageTelemetry.shared.readLockedAvailabilityState(lockTimeout: 2.0) },
            authorizeResume: { installationID, resume in
                UsageTelemetry.shared.authorizeAndResume(installationID: installationID, timeout: 2.0, resume: resume)
            },
            authorizeResumeDetailed: { installationID, resume in
                UsageTelemetry.shared.authorizeAndResumeDetailed(installationID: installationID, timeout: 2.0, resume: resume)
            },
            clientVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        )
        activeClient = created
        return created
    }
    static func makeIsolatedForTesting() -> PromotionAttributionController {
        PromotionAttributionController(observeNotifications: false)
    }
    /// Test hook allowing deterministic verification of promotion failure and retry handling (H10-52).
    var failurePresenterForTesting: ((PromotionClaimError, (() -> Void)?) -> Void)?
    /// Test hooks for pre-confirmation availability retry lifetime verification (H11-31).
    var availabilityLookupForTesting: ((@escaping (UsageTelemetry.AvailabilityState) -> Void) -> Void)?
    var nowProviderForTesting: (() -> Date)?
    var unavailableAvailabilityPresenterForTesting: ((PromotionClaimRequest, @escaping () -> Void) -> Void)?
    var confirmationHookForTesting: ((PromotionClaimRequest, String) -> Void)?
    /// Optional test seam simulating user confirmation modal return (so clock advance during the
    /// open dialog can be verified without blocking on a real modal alert, H24-43).
    var confirmationModalRunnerForTesting: ((PromotionClaimRequest, String) -> Bool)?
    var redeemExecutorForTesting: ((PromotionClaimRequest, String) -> Void)?
    private init(observeNotifications: Bool = true) {
        guard observeNotifications else { return }
        let handleSettingsChange: (Notification) -> Void = { [weak self] _ in
            guard let self else { return }
            UsageTelemetry.shared.readAvailabilityStateAsync { [weak self] availability in
                guard let self else { return }
                if case .enabled = availability { return }
                self.generation = UUID(); self.cancelActiveClient()
                if let alert = self.confirmation, NSApp.modalWindow === alert.window { NSApp.abortModal() }
            }
        }
        observer = NotificationCenter.default.addObserver(forName: UsageTelemetry.settingsChanged, object: nil, queue: .main, using: handleSettingsChange)
        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: UsageTelemetry.distributedSettingsChanged,
            object: nil,
            queue: .main,
            using: handleSettingsChange
        )
    }
    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let distributedObserver { DistributedNotificationCenter.default().removeObserver(distributedObserver) }
    }
    private static func currentInstallation() -> String? {
        if case .enabled(let installationID, _) = UsageTelemetry.shared.readLockedAvailabilityState(lockTimeout: 2.0) {
            return installationID
        }
        return nil
    }
    /// Evaluates telemetry availability before presenting a promotion prompt so unreadable state
    /// is never misreported as an explicit opt-out (H7-19).
    static func availabilityForPromotion(telemetry: UsageTelemetry = .shared) -> UsageTelemetry.AvailabilityState {
        telemetry.availabilityState
    }

    static func availabilityForPromotionAsync(
        telemetry: UsageTelemetry = .shared,
        completion: @escaping (UsageTelemetry.AvailabilityState) -> Void
    ) {
        telemetry.readAvailabilityStateAsync(completion: completion)
    }

    @discardableResult func receive(_ url: URL) -> Bool {
        guard PromotionClaimRequest.handles(url) else { return false }
        let now = (nowProviderForTesting ?? Date.init)()
        let request = PromotionClaimRequest(url: url, receivedAt: now)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let request else { self.showFailure(.invalidLink, retry: nil); return }
            self.generation = UUID(); let generation = self.generation
            self.cancelActiveClient()
            self.checkAvailabilityAndConfirm(request, generation: generation)
        }
        return true
    }

    /// Evaluates telemetry availability for an already-parsed `PromotionClaimRequest` so pre-confirmation
    /// retries keep the original `claimID` and 600-second receipt lifetime (H8-21, H11-31).
    private func checkAvailabilityAndConfirm(_ request: PromotionClaimRequest, generation: UUID) {
        let now = (nowProviderForTesting ?? Date.init)()
        if now.timeIntervalSince(request.receivedAt) >= 600 {
            showFailure(.expired, retry: nil)
            return
        }
        let lookup: (@escaping (UsageTelemetry.AvailabilityState) -> Void) -> Void = availabilityLookupForTesting ?? { cb in
            Self.availabilityForPromotionAsync(completion: cb)
        }
        lookup { [weak self] availability in
            guard let self, self.generation == generation else { return }
            let afterLookupNow = (self.nowProviderForTesting ?? Date.init)()
            if afterLookupNow.timeIntervalSince(request.receivedAt) >= 600 {
                self.showFailure(.expired, retry: nil)
                return
            }
            switch availability {
            case .disabled:
                let alert = NSAlert(); alert.messageText = ErrorFeedback.text("Usage Statistics Are Off")
                alert.informativeText = ErrorFeedback.text("No promotion source will be shared. You can keep using FluxMarkdown with statistics turned off.")
                alert.addButton(withTitle: ErrorFeedback.text("Close")); alert.runModal(); return
            case .unavailable:
                let retry: () -> Void = { [weak self] in
                    guard let self, self.generation == generation else { return }
                    let retryNow = (self.nowProviderForTesting ?? Date.init)()
                    if retryNow.timeIntervalSince(request.receivedAt) >= 600 {
                        self.showFailure(.expired, retry: nil)
                    } else {
                        self.checkAvailabilityAndConfirm(request, generation: generation)
                    }
                }
                if let hook = self.unavailableAvailabilityPresenterForTesting {
                    hook(request, retry)
                    return
                }
                let incident = ErrorFeedback.capture(.usageSettings, reason: .operationFailed, stage: "usage-read", useCachedPreferences: true)
                ErrorFeedback.present(
                    incident,
                    guidance: ErrorFeedback.text("Usage statistics status could not be read. Try again or turn statistics off explicitly."),
                    recoveryTitle: "Try Again",
                    recovery: retry
                )
                return
            case .enabled(let installation, _):
                if let hook = self.confirmationHookForTesting {
                    hook(request, installation)
                    return
                }
                let confirmed: Bool
                if let modalRunner = self.confirmationModalRunnerForTesting {
                    confirmed = modalRunner(request, installation)
                } else {
                    let alert = NSAlert(); self.confirmation = alert
                    alert.messageText = ErrorFeedback.text("Share This Promotion Source?")
                    alert.informativeText = ErrorFeedback.text("Link this promotion to your random installation identifier to help measure its effectiveness. No document information is sent. This is optional and does not count as reading activity.")
                    alert.addButton(withTitle: ErrorFeedback.text("Share Source"))
                    alert.addButton(withTitle: ErrorFeedback.text("Not Now"))
                    NSApp.activate(ignoringOtherApps: true)
                    let response = alert.runModal(); self.confirmation = nil
                    confirmed = (response == .alertFirstButtonReturn)
                }
                guard confirmed, self.generation == generation else { return }
                let afterConfirmNow = (self.nowProviderForTesting ?? Date.init)()
                if afterConfirmNow.timeIntervalSince(request.receivedAt) >= 600 {
                    self.showFailure(.expired, retry: nil)
                    return
                }
                self.send(request, installation: installation, generation: generation)
            }
        }
    }
    private func send(_ request: PromotionClaimRequest, installation: String, generation: UUID) {
        guard self.generation==generation else{return}
        let now = (nowProviderForTesting ?? Date.init)()
        if now.timeIntervalSince(request.receivedAt) >= 600 {
            showFailure(.expired, retry: nil)
            return
        }
        if let executor = redeemExecutorForTesting {
            executor(request, installation)
            return
        }
        ensureClient().redeem(request,installationID:installation){[weak self] result in
            guard let self,self.generation==generation else{return}
            switch result {
            case .success:
                let alert=NSAlert();alert.messageText=ErrorFeedback.text("Promotion Source Linked")
                alert.informativeText=ErrorFeedback.text("Thank you. The source is linked to this installation. Effective use and return visits are measured separately when usage statistics are enabled.")
                alert.addButton(withTitle:ErrorFeedback.text("Close"));alert.runModal()
            case .failure(let error):
                if [.cancelled, .disabled, .identityChanged].contains(error) { return }
                // Preserve the original claimID and offer bounded retry on transient telemetry lock timeouts (.unavailable) too (H10-52, H24-43).
                let failNow = (self.nowProviderForTesting ?? Date.init)()
                let retry: (() -> Void)? = [.network, .service, .unavailable].contains(error) && failNow.timeIntervalSince(request.receivedAt) < 600
                    ? { [weak self] in self?.send(request, installation: installation, generation: generation) }
                    : nil
                self.showFailure(error, retry: retry)
            }
        }
    }
    private func showFailure(_ error: PromotionClaimError, retry: (() -> Void)?) {
        if let presenter = failurePresenterForTesting {
            presenter(error, retry)
            return
        }
        let stage = (error == .unavailable) ? "usage-read" : "promotion-claim"
        let incident = ErrorFeedback.capture(
            .attribution,
            error: error,
            reason: error == .invalidLink ? .invalidInput : .operationFailed,
            stage: stage,
            useCachedPreferences: true
        )
        let guidance: String? = (error == .unavailable)
            ? ErrorFeedback.text("Usage statistics status could not be read. Try again or turn statistics off explicitly.")
            : nil
        ErrorFeedback.present(
            incident,
            guidance: guidance,
            recoveryTitle: retry == nil ? "Open Promotion Page" : "Try Again",
            recovery: retry ?? {
                if !NSWorkspace.shared.open(PromotionClaimClient.promotionPage) {
                    let failed = ErrorFeedback.capture(.browser, useCachedPreferences: true)
                    ErrorFeedback.present(failed, recoveryTitle: "Copy Link", recovery: {
                        SafePasteboard.copyLinkWithAlertFallback(PromotionClaimClient.promotionPage.absoluteString)
                    })
                }
            }
        )
    }

    /// Exposed internally for deterministic testing of `.unavailable` retry preserving claim ID (H10-52).
    func handleClaimResultForTesting(
        _ result: Result<PromotionClaimAcknowledgement, PromotionClaimError>,
        request: PromotionClaimRequest,
        installation: String,
        retryAction: @escaping (PromotionClaimRequest) -> Void
    ) {
        if case .failure(let error) = result {
            if [.cancelled, .disabled, .identityChanged].contains(error) { return }
            let now = (nowProviderForTesting ?? Date.init)()
            let retry: (() -> Void)? = [.network, .service, .unavailable].contains(error) && now.timeIntervalSince(request.receivedAt) < 600
                ? { [weak self] in
                    let retryNow = (self?.nowProviderForTesting ?? Date.init)()
                    if retryNow.timeIntervalSince(request.receivedAt) >= 600 {
                        self?.showFailure(.expired, retry: nil)
                    } else {
                        retryAction(request)
                    }
                }
                : nil
            showFailure(error, retry: retry)
        }
    }
}
