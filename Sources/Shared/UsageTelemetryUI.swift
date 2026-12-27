import AppKit
import Foundation

extension UsageTelemetry {
    /// Test hook allowing tests to intercept preference-failure presentation and invoke the recovery closure without blocking on NSAlert.
    static var preferenceFailurePresenterForTesting: ((ErrorIncident, String, String, @escaping () -> Void) -> Void)?

    static func showPreferenceFailure(
        requestedEnabled: Bool = false,
        telemetry: UsageTelemetry = .shared,
        incident: ErrorIncident? = nil,
        retryActionOverride: (() -> Void)? = nil,
        onSuccess: ((Bool) -> Void)? = nil
    ) {
        let stage = requestedEnabled ? "usage-enable" : "usage-disable"
        // QS-08 & H-15: Reuse a retained failed-write incident when provided, or capture from
        // the in-memory preference snapshot so a stalled preference directory never blocks main.
        let resolvedIncident = incident ?? ErrorFeedback.capture(.usageSettings, stage: stage, useCachedPreferences: true)
        let titleKey = requestedEnabled ? "Turn On Usage Statistics" : "Turn Off Usage Statistics"
        let guidanceKey = resolvedIncident.guidance
        let retryAction: () -> Void = retryActionOverride ?? {
            telemetry.setEnabledAsync(requestedEnabled) { saved in
                if saved {
                    onSuccess?(requestedEnabled)
                } else {
                    showPreferenceFailure(requestedEnabled: requestedEnabled, telemetry: telemetry, onSuccess: onSuccess)
                }
            }
        }
        if let testPresenter = preferenceFailurePresenterForTesting {
            testPresenter(resolvedIncident, ErrorFeedback.text(guidanceKey), ErrorFeedback.text(titleKey), retryAction)
            return
        }
        ErrorFeedback.present(
            resolvedIncident,
            guidance: ErrorFeedback.text(guidanceKey),
            recoveryTitle: ErrorFeedback.text(titleKey),
            recovery: retryAction
        )
    }
}

private final class UsageActionButton: NSButton {
    var actionBlock: (() -> Void)?
    @objc func invoke() { actionBlock?() }
}

/// No file identity is persisted: the URL only distinguishes the current UI document.
final class UsageTelemetrySession {
    private weak var view: NSView?
    private var document: URL?
    private var timer: Timer?
    private var ready = false
    private var hostVisible = false
    private var counted = false
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private var lastSecond: Int = 0
    private var pendingSeconds = 0
    private var pendingSpans: [UsageTelemetryState.ActivitySpan] = []
    private var pendingDate = Date()
    private var generation = ""
    private weak var disclosureBanner: NSView?
    private weak var disclosureLabel: NSTextField?
    private weak var disclosureTurnOffButton: NSButton?
    private weak var disclosureDismissButton: NSButton?
    private var disclosureBottomConstraint: NSLayoutConstraint?
    private var bottomOverlayInset: CGFloat = 0
    private var pendingDeferredDisclosure = false
    private var snapshotReadInFlight = false
    private var sessionEpoch: UInt64 = 0
    private var noticeObserver: NSObjectProtocol?
    private let source: String
    private let telemetry: UsageTelemetry
    private let clock: () -> Date
    init(source: String, telemetry: UsageTelemetry = .shared, clock: @escaping () -> Date = Date.init) {
        self.source = source
        self.telemetry = telemetry
        self.clock = clock
        self.pendingDate = clock()
        self.noticeObserver = NotificationCenter.default.addObserver(
            forName: IncidentNotice.didChangeVisibilityNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let observedView = note.object as? NSView else { return }
            self.handleNoticeVisibilityChanged(in: observedView)
        }
    }
    func attach(_ view: NSView, document: URL?) {
        self.view = view
        if self.document != document {
            flush()
            self.document = document
            counted = false
            ready = false
            pendingDeferredDisclosure = false
            sessionEpoch &+= 1
        }
        if timer == nil {
            lastTick = ProcessInfo.processInfo.systemUptime
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        }
    }
    func setHostVisible(_ visible: Bool) { hostVisible = visible; if visible { sample(seconds: 0) } else { flush() } }
    func rendered(now: Date? = nil) {
        ready = true
        if document != nil && timer == nil {
            lastTick = ProcessInfo.processInfo.systemUptime
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        }
        sample(seconds: 0, now: now ?? clock())
    }
    func rendering() { flush(); ready = false; sessionEpoch &+= 1 }
    /// Pauses reading counters during renderer termination while preserving session identity,
    /// visibility, and view-counted state so same-window recovery resumes seconds without double-counting views.
    func pauseForRendererLoss() { flush(); timer?.invalidate(); timer = nil; ready = false; sessionEpoch &+= 1 }
    func stop() {
        flush()
        timer?.invalidate()
        timer = nil
        ready = false
        counted = false
        document = nil
        hostVisible = false
        pendingDeferredDisclosure = false
        sessionEpoch &+= 1
        view = nil
    }
    /// Test hook notified on main right after each async snapshot completion is handled (B13-39).
    var onSnapshotCallbackFinishedForTesting: (() -> Void)?
    /// Test hook allowing deterministic tick advancement without waiting for a 1s RunLoop timer.
    func simulateTickForTesting(seconds: Int = 1, now: Date = Date()) { sample(seconds: seconds, now: now) }
    /// Test hook allowing deterministic delayed-tick gap flushes with an injected clock (Q30-20).
    func simulateDelayedGapFlushForTesting(at now: Date) { flush(at: now) }
    deinit {
        if let noticeObserver { NotificationCenter.default.removeObserver(noticeObserver) }
        flush()
        timer?.invalidate()
    }
    private func flush(at flushNow: Date? = nil) {
        if pendingSeconds > 0 {
            // Q30-20: Keep `pendingDate` strictly for day attribution and activity spans while
            // reading the current clock at upload preparation so delayed flushes never backdate
            // outgoing upload timestamps or shorten the 1-hour interval.
            let uploadTime = max(pendingDate, flushNow ?? clock())
            telemetry.record(
                source: source,
                seconds: pendingSeconds,
                views: 0,
                installationID: generation,
                now: pendingDate,
                uploadNow: uploadTime,
                spans: pendingSpans.isEmpty ? nil : pendingSpans
            )
        }
        pendingSeconds = 0
        pendingSpans.removeAll(keepingCapacity: true)
    }
    private func tick() {
        let uptime = ProcessInfo.processInfo.systemUptime
        let elapsed = uptime - lastTick; lastTick = uptime
        let now = clock()
        guard elapsed > 0, elapsed < 2.5 else { flush(at: now); return }
        sample(seconds: 1, now: now)
    }
    private func requestSnapshotRefresh(now: Date, pendingTickSeconds: Int = 0) {
        guard !snapshotReadInFlight, ready, let expectedDoc = document, let expectedView = view else { return }
        snapshotReadInFlight = true
        let expectedEpoch = sessionEpoch
        telemetry.readSnapshotAsync { [weak self, weak expectedView] state in
            guard let self else { return }
            defer { self.onSnapshotCallbackFinishedForTesting?() }
            self.snapshotReadInFlight = false
            guard self.sessionEpoch == expectedEpoch,
                  self.document == expectedDoc,
                  let currentView = self.view,
                  let expectedView,
                  currentView === expectedView,
                  self.isCurrentlyVisibleForDisclosure(in: currentView) else {
                return
            }
            guard let state else {
                self.pendingSeconds = 0
                self.pendingSpans.removeAll(keepingCapacity: true)
                return
            }
            self.applySnapshot(state, in: currentView, seconds: pendingTickSeconds, now: now)
        }
    }

    private func applySnapshot(_ state: UsageTelemetry.Snapshot, in view: NSView, seconds: Int, now: Date) {
        if generation != state.installationID {
            pendingSeconds = 0
            pendingSpans.removeAll(keepingCapacity: true)
            counted = false
            generation = state.installationID
        }
        guard state.enabled else {
            pendingSeconds = 0
            pendingSpans.removeAll(keepingCapacity: true)
            pendingDeferredDisclosure = false
            disclosureBanner?.removeFromSuperview()
            disclosureBanner = nil
            disclosureBottomConstraint = nil
            return
        }
        if !state.disclosed {
            if IncidentNotice.hasVisibleNotice(in: view) || !isCurrentlyVisibleForDisclosure(in: view) {
                // Defer first-use disclosure AND suspend usage recording while a recovery notice
                // occupies the bottom edge so no reading time or view count is recorded before
                // the user has visibly seen the first-use explanation and Turn Off control (Q8-14, Q14-12, Q15-01).
                pendingDeferredDisclosure = true
                pendingSeconds = 0
                pendingSpans.removeAll(keepingCapacity: true)
                return
            } else {
                let expectedEpoch = sessionEpoch
                let expectedDoc = document
                pendingDeferredDisclosure = false
                disclose(in: view)
                // Recheck the final notice stack, host visibility, document epoch, and installation
                // after mounting the banner before committing first-use disclosure and counting (Q15-01).
                if let banner = disclosureBanner,
                   banner.superview === view,
                   !banner.isHidden,
                   !IncidentNotice.hasVisibleNotice(in: view),
                   sessionEpoch == expectedEpoch,
                   document == expectedDoc,
                   generation == state.installationID,
                   isCurrentlyVisibleForDisclosure(in: view) {
                    telemetry.markDisclosed(for: state.installationID)
                } else {
                    pendingDeferredDisclosure = true
                    pendingSeconds = 0
                    pendingSpans.removeAll(keepingCapacity: true)
                    return
                }
            }
        } else {
            pendingDeferredDisclosure = false
        }
        if UsageTelemetryState.day(now) != UsageTelemetryState.day(pendingDate) { flush(at: now) }
        pendingDate = now
        let second = Int(now.timeIntervalSince1970)
        if seconds > 0 {
            let endSec = Int64(second) + 1
            let startSec = endSec - Int64(seconds)
            if let last = pendingSpans.last, startSec <= last.end && endSec >= last.start {
                pendingSpans[pendingSpans.count - 1].start = min(last.start, startSec)
                pendingSpans[pendingSpans.count - 1].end = max(last.end, endSec)
            } else {
                pendingSpans.append(UsageTelemetryState.ActivitySpan(start: startSec, end: endSec))
            }
            pendingSeconds += seconds
        }
        if !counted {
            telemetry.record(source: source, seconds: 0, views: 1, installationID: generation, now: now, uploadNow: now)
            counted = true
        }
        if pendingSeconds >= 15 { flush(at: now) }
    }

    private func sample(seconds: Int, now: Date? = nil) {
        let sampleNow = now ?? clock()
        guard ready, document != nil, let view else { return }
        if source == "quicklook" {
            guard hostVisible else { flush(at: sampleNow); return }
        } else {
            guard let window = view.window, window.isVisible, !window.isMiniaturized,
                  window.occlusionState.contains(.visible), NSApp.isActive, window.isKeyWindow else { flush(at: sampleNow); return }
        }
        let now = sampleNow
        let second = Int(now.timeIntervalSince1970)
        if seconds > 0 { guard second != lastSecond else { return }; lastSecond = second }
        // Coalesce an off-main filesystem snapshot refresh so the 1 Hz UI timer NEVER runs stat/read/write
        // on the main thread; suspend accounting while initial consent state is still unknown (Q12-13).
        if let cached = telemetry.peekCachedSnapshot() {
            applySnapshot(cached, in: view, seconds: seconds, now: now)
            requestSnapshotRefresh(now: now, pendingTickSeconds: 0)
        } else {
            requestSnapshotRefresh(now: now, pendingTickSeconds: 0)
        }
    }
    func setBottomInset(_ inset: CGFloat) {
        let clamped = max(0, inset)
        bottomOverlayInset = clamped
        disclosureBottomConstraint?.constant = -(8 + clamped)
    }
    private func isCurrentlyVisibleForDisclosure(in view: NSView) -> Bool {
        guard ready, document != nil else { return false }
        if source == "quicklook" {
            return hostVisible
        }
        guard let window = view.window, window.isVisible, !window.isMiniaturized,
              window.occlusionState.contains(.visible), NSApp.isActive, window.isKeyWindow else {
            return false
        }
        return true
    }

    func handleNoticeVisibilityChanged(in observedView: NSView) {
        guard let view, view === observedView else { return }
        let hasNotice = IncidentNotice.hasVisibleNotice(in: view)
        if hasNotice {
            disclosureBanner?.isHidden = true
            return
        }
        if let banner = disclosureBanner, banner.superview === view {
            banner.isHidden = false
            return
        }
        guard pendingDeferredDisclosure else { return }
        // Revalidate readiness, active document, visibility, and current installation without main-thread I/O
        // before marking first-use disclosure as shown (Q9-15, Q12-13).
        guard isCurrentlyVisibleForDisclosure(in: view) else { return }
        let now = clock()
        if let cached = telemetry.peekCachedSnapshot() {
            applySnapshot(cached, in: view, seconds: 0, now: now)
        }
        requestSnapshotRefresh(now: now, pendingTickSeconds: 0)
    }
    /// Restores reading-time readiness on an already-displayed page after a cancelled automatic
    /// Follow render (e.g. `pausedWhileWaiting`) without recounting a view (Q25-09).
    func restoreReadyForRetainedPage() {
        guard document != nil else { return }
        ready = true
    }

    /// Updates a currently visible disclosure banner's text, buttons, and layout direction when
    /// the UI language changes without mutating disclosure state or resurrecting a dismissed banner (Q25-14).
    func refreshLocalization() {
        guard let banner = disclosureBanner, banner.superview != nil else { return }
        disclosureLabel?.stringValue = ErrorFeedback.text("Usage statistics are on: random installation identifier, app/system versions, CPU architecture, system timezone, daily reading time, view counts, and first-use measurement. No document names or contents. You can turn this off in Settings.")
        disclosureTurnOffButton?.title = ErrorFeedback.text("Turn Off Usage Statistics")
        disclosureDismissButton?.title = ErrorFeedback.text("Dismiss")
        let direction: NSUserInterfaceLayoutDirection = LocalizationManager.isRightToLeft ? .rightToLeft : .leftToRight
        banner.userInterfaceLayoutDirection = direction
        disclosureLabel?.userInterfaceLayoutDirection = direction
        disclosureLabel?.alignment = LocalizationManager.isRightToLeft ? .right : .left
        disclosureTurnOffButton?.userInterfaceLayoutDirection = direction
        disclosureDismissButton?.userInterfaceLayoutDirection = direction
    }

    private func disclose(in view: NSView) {
        if let existing = disclosureBanner, existing.superview === view {
            existing.isHidden = IncidentNotice.hasVisibleNotice(in: view)
            refreshLocalization()
            return
        }
        let banner = NSStackView(); banner.orientation = .vertical; banner.alignment = .leading
        banner.wantsLayer = true; banner.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        banner.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        let text = NSTextField(wrappingLabelWithString: ErrorFeedback.text("Usage statistics are on: random installation identifier, app/system versions, CPU architecture, system timezone, daily reading time, view counts, and first-use measurement. No document names or contents. You can turn this off in Settings."))
        banner.addArrangedSubview(text)
        let actions = NSStackView()
        var turnOffBtn: NSButton?
        var dismissBtn: NSButton?
        for (key, disable) in [("Turn Off Usage Statistics", true), ("Dismiss", false)] {
            let button = UsageActionButton(title: ErrorFeedback.text(key), target: nil, action: #selector(UsageActionButton.invoke))
            button.target = button
            if disable { turnOffBtn = button } else { dismissBtn = button }
            button.actionBlock = { [weak self, weak banner, telemetry] in
                if disable {
                    telemetry.setEnabledAsync(false) { saved in
                        if !saved {
                            UsageTelemetry.showPreferenceFailure(requestedEnabled: false, telemetry: telemetry) { [weak self, weak banner] _ in
                                banner?.removeFromSuperview()
                                if self?.disclosureBanner === banner {
                                    self?.disclosureBanner = nil
                                    self?.disclosureLabel = nil
                                    self?.disclosureTurnOffButton = nil
                                    self?.disclosureDismissButton = nil
                                    self?.disclosureBottomConstraint = nil
                                }
                            }
                            return
                        }
                        banner?.removeFromSuperview()
                        if self?.disclosureBanner === banner {
                            self?.disclosureBanner = nil
                            self?.disclosureLabel = nil
                            self?.disclosureTurnOffButton = nil
                            self?.disclosureDismissButton = nil
                            self?.disclosureBottomConstraint = nil
                        }
                    }
                    return
                }
                banner?.removeFromSuperview()
                if self?.disclosureBanner === banner {
                    self?.disclosureBanner = nil
                    self?.disclosureLabel = nil
                    self?.disclosureTurnOffButton = nil
                    self?.disclosureDismissButton = nil
                    self?.disclosureBottomConstraint = nil
                }
            }
            actions.addArrangedSubview(button)
        }
        banner.addArrangedSubview(actions); banner.translatesAutoresizingMaskIntoConstraints = false
        disclosureBanner?.removeFromSuperview()
        disclosureBanner = banner
        disclosureLabel = text
        disclosureTurnOffButton = turnOffBtn
        disclosureDismissButton = dismissBtn
        banner.isHidden = IncidentNotice.hasVisibleNotice(in: view)
        view.addSubview(banner)
        refreshLocalization()
        let bottom = banner.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -(8 + bottomOverlayInset))
        disclosureBottomConstraint = bottom
        NSLayoutConstraint.activate([banner.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            banner.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            bottom])
    }
}
