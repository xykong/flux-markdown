import AppKit
import Foundation

extension UsageTelemetry {
    /// Test hook allowing tests to intercept preference-failure presentation and invoke the recovery closure without blocking on NSAlert.
    static var preferenceFailurePresenterForTesting: ((ErrorIncident, String, String, @escaping () -> Void) -> Void)?

    static func showPreferenceFailure(
        requestedEnabled: Bool = false,
        telemetry: UsageTelemetry = .shared,
        onSuccess: ((Bool) -> Void)? = nil
    ) {
        let stage = requestedEnabled ? "usage-enable" : "usage-disable"
        let incident = ErrorFeedback.capture(.usageSettings, stage: stage)
        let titleKey = requestedEnabled ? "Turn On Usage Statistics" : "Turn Off Usage Statistics"
        let guidanceKey = incident.guidance
        let retryAction: () -> Void = {
            if telemetry.setEnabled(requestedEnabled) {
                onSuccess?(requestedEnabled)
            } else {
                showPreferenceFailure(requestedEnabled: requestedEnabled, telemetry: telemetry, onSuccess: onSuccess)
            }
        }
        if let testPresenter = preferenceFailurePresenterForTesting {
            testPresenter(incident, ErrorFeedback.text(guidanceKey), ErrorFeedback.text(titleKey), retryAction)
            return
        }
        ErrorFeedback.present(
            incident,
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
    private let source: String
    private let telemetry: UsageTelemetry
    init(source: String, telemetry: UsageTelemetry = .shared) { self.source = source; self.telemetry = telemetry }
    func attach(_ view: NSView, document: URL?) {
        self.view = view
        if self.document != document { flush(); self.document = document; counted = false; ready = false }
        if timer == nil {
            lastTick = ProcessInfo.processInfo.systemUptime
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        }
    }
    func setHostVisible(_ visible: Bool) { hostVisible = visible; if visible { sample(seconds: 0) } else { flush() } }
    func rendered(now: Date = Date()) {
        ready = true
        if document != nil && timer == nil {
            lastTick = ProcessInfo.processInfo.systemUptime
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        }
        sample(seconds: 0, now: now)
    }
    func rendering() { flush(); ready = false }
    /// Pauses reading counters during renderer termination while preserving session identity,
    /// visibility, and view-counted state so same-window recovery resumes seconds without double-counting views.
    func pauseForRendererLoss() { flush(); timer?.invalidate(); timer = nil; ready = false }
    func stop() { flush(); timer?.invalidate(); timer = nil; ready = false; counted = false; document = nil; hostVisible = false }
    /// Test hook allowing deterministic tick advancement without waiting for a 1s RunLoop timer.
    func simulateTickForTesting(seconds: Int = 1, now: Date = Date()) { sample(seconds: seconds, now: now) }
    deinit { flush(); timer?.invalidate() }
    private func flush() {
        if pendingSeconds > 0 {
            telemetry.record(
                source: source,
                seconds: pendingSeconds,
                views: 0,
                installationID: generation,
                now: pendingDate,
                spans: pendingSpans.isEmpty ? nil : pendingSpans
            )
        }
        pendingSeconds = 0
        pendingSpans.removeAll(keepingCapacity: true)
    }
    private func tick() {
        let uptime = ProcessInfo.processInfo.systemUptime
        let elapsed = uptime - lastTick; lastTick = uptime
        guard elapsed > 0, elapsed < 2.5 else { flush(); return }
        sample(seconds: 1)
    }
    private func sample(seconds: Int, now: Date = Date()) {
        guard ready, document != nil, let view else { return }
        if source == "quicklook" {
            guard hostVisible else { flush(); return }
        } else {
            guard let window = view.window, window.isVisible, !window.isMiniaturized,
                  window.occlusionState.contains(.visible), NSApp.isActive, window.isKeyWindow else { flush(); return }
        }
        let second = Int(now.timeIntervalSince1970)
        if seconds > 0 { guard second != lastSecond else { return }; lastSecond = second }
        guard let state = telemetry.readSnapshot() else { pendingSeconds = 0; pendingSpans.removeAll(keepingCapacity: true); return }
        if generation != state.installationID { pendingSeconds = 0; pendingSpans.removeAll(keepingCapacity: true); counted = false; generation = state.installationID }
        guard state.enabled else {
            pendingSeconds = 0
            pendingSpans.removeAll(keepingCapacity: true)
            disclosureBanner?.removeFromSuperview()
            disclosureBanner = nil
            return
        }
        if !state.disclosed {
            telemetry.markDisclosed(for: state.installationID)
            disclose(in: view)
        }
        if UsageTelemetryState.day(now) != UsageTelemetryState.day(pendingDate) { flush() }
        pendingDate = now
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
        if !counted { telemetry.record(source: source, seconds: 0, views: 1, installationID: generation, now: now); counted = true }
        if pendingSeconds >= 15 { flush() }
    }
    private func disclose(in view: NSView) {
        let banner = NSStackView(); banner.orientation = .vertical; banner.alignment = .leading
        banner.wantsLayer = true; banner.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        banner.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        let text = NSTextField(wrappingLabelWithString: NSLocalizedString("Usage statistics are on: random installation identifier, app/system versions, CPU architecture, system timezone, daily reading time, view counts, and first-use measurement. No document names or contents. You can turn this off in Settings.", comment: "Telemetry disclosure"))
        banner.addArrangedSubview(text)
        let actions = NSStackView()
        for (key, disable) in [("Turn Off Usage Statistics", true), ("Dismiss", false)] {
            let button = UsageActionButton(title: NSLocalizedString(key, comment: "Telemetry action"), target: nil, action: #selector(UsageActionButton.invoke))
            button.target = button
            button.actionBlock = { [weak self, weak banner, telemetry] in
                if disable, !telemetry.setEnabled(false) {
                    UsageTelemetry.showPreferenceFailure(requestedEnabled: false, telemetry: telemetry) { [weak self, weak banner] _ in
                        banner?.removeFromSuperview()
                        if self?.disclosureBanner === banner { self?.disclosureBanner = nil }
                    }
                    return
                }
                banner?.removeFromSuperview()
                if self?.disclosureBanner === banner { self?.disclosureBanner = nil }
            }
            actions.addArrangedSubview(button)
        }
        banner.addArrangedSubview(actions); banner.translatesAutoresizingMaskIntoConstraints = false
        disclosureBanner?.removeFromSuperview()
        disclosureBanner = banner
        view.addSubview(banner)
        NSLayoutConstraint.activate([banner.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            banner.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            banner.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8)])
    }
}
