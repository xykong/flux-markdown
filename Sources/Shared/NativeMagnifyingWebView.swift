import AppKit
import WebKit

class NativeMagnifyingWebView: WKWebView {
    override func accessibilityChildren() -> [Any]? {
        var children = super.accessibilityChildren() ?? []
        // WebKit normally exposes its remote document tree, omitting native overlays.
        for notice in subviews.compactMap({ $0 as? IncidentNotice }) where !notice.isHidden {
            if !children.contains(where: { ($0 as? NSView) === notice }) { children.append(notice) }
        }
        return children
    }

    /// Test-injectable default preference provider (defaults to `AppearancePreference.shared`).
    internal static var defaultAppearancePreferencesProvider: () -> AppearancePreference = { .shared }
    /// Per-instance preference override for isolated tests (P2-03).
    internal var appearancePreferences: AppearancePreference?
    internal var resolvedAppearancePreferences: AppearancePreference {
        appearancePreferences ?? Self.defaultAppearancePreferencesProvider()
    }

    private var magnificationGestureRecognizer: NSMagnificationGestureRecognizer?
    private var magnificationBase: CGFloat = 1.0
    private var gestureAnchor: CGPoint?
    private var readingGestureID = 0
    private var finishingGesture = false
    private var pinchSample = 0
    private var lastPinchDelta: CGFloat = 0
    private var syncingPinchResult = false
    /// Monotonic counter incremented on every user-initiated or host-commanded zoom interaction
    /// so a slow render completing later never overwrites a newer zoom with its captured snapshot (H34-06).
    private(set) var userZoomRevision: UInt64 = 0

    func recordUserZoomInteraction() {
        userZoomRevision &+= 1
    }

    /// The reading column owns zoom; application chrome stays at 100%.
    var readingZoom: CGFloat = 1.0 {
        didSet {
            if syncingPinchResult { return }
            pinchSample += 1
            userZoomRevision &+= 1
            let value = min(3, max(0.5, readingZoom))
            guard readingZoom.isFinite else { readingZoom = oldValue; return }
            if value != readingZoom { readingZoom = value }
            let point = gestureAnchor.map { ", {x: \($0.x), y: \($0.y), gesture: \(readingGestureID), finished: \(finishingGesture)}" } ?? ""
            evaluateJavaScript("window.requestZoomLevel?.(\(value)\(point))", completionHandler: nil)
        }
    }

    func stepReadingZoom(_ delta: CGFloat? = nil, completion: ((Bool) -> Void)? = nil) {
        pinchSample += 1
        userZoomRevision &+= 1
        let sample = pinchSample
        let argument = delta.map { String(Double($0)) } ?? "null"
        evaluateJavaScript("window.stepReadingZoom?.(\(argument))") { [weak self] value, error in
            guard let self, self.pinchSample == sample else {
                completion?(false)
                return
            }
            guard error == nil, let level = value as? NSNumber, level.doubleValue.isFinite else {
                completion?(false)
                return
            }
            self.adoptReadingZoom(CGFloat(level.doubleValue), fromUserInteraction: true)
            self.resolvedAppearancePreferences.zoomLevel = self.readingZoom
            completion?(true)
        }
    }

    func adoptReadingZoom(_ value: CGFloat, fromUserInteraction: Bool = false) {
        guard value.isFinite else { return }
        pinchSample += 1
        if fromUserInteraction {
            userZoomRevision &+= 1
        }
        syncingPinchResult=true
        readingZoom=min(3,max(0.5,value))
        syncingPinchResult=false
    }

    /// Optional hook observing JavaScript evaluated by non-interactive zoom sync in tests (R61 Q-F02).
    internal var zoomJavaScriptEvaluatorForTesting: ((String) -> Void)?

    /// Applies a hydrated global zoom preference without bumping `userZoomRevision` and informs
    /// the renderer that this zoom came from restoration so pending per-document reading snapshots
    /// remain eligible until real user zoom/scroll input occurs (R61 Q-F02).
    func applyHydratedGlobalZoom(_ value: CGFloat) {
        guard value.isFinite else { return }
        let clamped = min(3.0, max(0.5, value))
        adoptReadingZoom(clamped, fromUserInteraction: false)
        let js = "window.applyRestoredZoomLevel?.(\(clamped))"
        if let evaluator = zoomJavaScriptEvaluatorForTesting {
            evaluator(js)
        } else {
            evaluateJavaScript(js, completionHandler: nil)
        }
    }

    /// Adopts a saved snapshot zoom from a completed render ONLY when no user zoom interaction
    /// occurred since that render started (H34-06).
    @discardableResult
    func adoptRenderSnapshotZoom(_ value: CGFloat, capturedUserZoomRevision: UInt64) -> Bool {
        guard userZoomRevision == capturedUserZoomRevision, value.isFinite else { return false }
        adoptReadingZoom(value, fromUserInteraction: false)
        return true
    }

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        configureNativeMagnification()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureNativeMagnification()
    }

    static func initialReadingZoom(from preferences: AppearancePreference) -> CGFloat {
        let level = preferences.zoomLevel
        guard level.isFinite else { return 1.0 }
        return min(3.0, max(0.5, level))
    }

    static func targetMagnification(current: CGFloat, delta: CGFloat) -> CGFloat {
        min(3.0, max(0.5, current * (1.0 + delta)))
    }

    static func shouldRouteControlWheelAsScroll(_ modifierFlags: NSEvent.ModifierFlags) -> Bool {
        modifierFlags.contains(.control) && !modifierFlags.contains(.command)
    }

    static func shouldApplyScrollWheelZoom(
        modifierFlags: NSEvent.ModifierFlags,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase
    ) -> Bool {
        guard modifierFlags.contains(.command) else { return false }
        return momentumPhase == [] && phase != .cancelled && phase != .mayBegin
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            guard Self.shouldApplyScrollWheelZoom(
                modifierFlags: event.modifierFlags,
                phase: event.phase,
                momentumPhase: event.momentumPhase
            ) else { return }
            stepReadingZoom(event.scrollingDeltaY * 0.01)
            return
        }
        if Self.shouldRouteControlWheelAsScroll(event.modifierFlags) {
            let deltaX = event.scrollingDeltaX
            let deltaY = event.scrollingDeltaY
            evaluateJavaScript("window.scrollReadingSurface ? window.scrollReadingSurface(\(deltaX), \(deltaY)) : window.scrollBy(\(deltaX), \(deltaY))", completionHandler: nil)
            return
        }
        super.scrollWheel(with: event)
    }

    enum ZoomKeyAction: Equatable, Hashable, CaseIterable {
        case zoomIn
        case zoomOut
        case reset

        static let menuOrder: [ZoomKeyAction] = [.reset, .zoomIn, .zoomOut]

        var menuTitleKey: String {
            switch self {
            case .reset: return "Reset Zoom"
            case .zoomIn: return "Zoom In"
            case .zoomOut: return "Zoom Out"
            }
        }

        var shortcutCharacter: Character {
            switch self {
            case .reset: return "0"
            case .zoomIn: return "="
            case .zoomOut: return "-"
            }
        }

        var notificationName: Notification.Name {
            switch self {
            case .reset: return .resetZoom
            case .zoomIn: return .zoomIn
            case .zoomOut: return .zoomOut
            }
        }

        var stepDelta: CGFloat? {
            switch self {
            case .reset: return nil
            case .zoomIn: return 0.1
            case .zoomOut: return -0.1
            }
        }

        func postNotification(target: AnyObject? = nil, to center: NotificationCenter = .default) {
            center.post(name: notificationName, object: target)
        }
    }

    static func zoomKeyAction(
        for modifierFlags: NSEvent.ModifierFlags,
        charactersIgnoringModifiers: String?
    ) -> ZoomKeyAction? {
        let normalized = modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let hasCommand = normalized.contains(.command)
        let hasControl = normalized.contains(.control)
        guard hasCommand != hasControl, !normalized.contains(.option) else { return nil }
        switch charactersIgnoringModifiers {
        case "+", "=":
            return .zoomIn
        case "-", "_":
            return .zoomOut
        case "0":
            return normalized.contains(.shift) ? nil : .reset
        default:
            return nil
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let action = Self.zoomKeyAction(
            for: event.modifierFlags,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers
        ) {
            switch action {
            case .zoomIn: stepReadingZoom(0.1)
            case .zoomOut: stepReadingZoom(-0.1)
            case .reset: stepReadingZoom()
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        let y = isFlipped ? location.y : bounds.height - location.y
        pinchSample += 1
        userZoomRevision &+= 1
        let sample = pinchSample
        evaluateJavaScript("window.resetZoomAt?.({x: \(location.x), y: \(y)})") { [weak self] result, _ in
            guard let self, self.pinchSample == sample, let level = result as? NSNumber else { return }
            self.userZoomRevision &+= 1
            self.syncingPinchResult = true
            self.readingZoom = CGFloat(level.doubleValue)
            self.syncingPinchResult = false
            self.resolvedAppearancePreferences.zoomLevel = self.readingZoom
        }
    }

    private func configureNativeMagnification() {
        allowsMagnification = false

        let recognizer = NSMagnificationGestureRecognizer(
            target: self,
            action: #selector(handleNativeMagnification(_:))
        )
        recognizer.delaysMagnificationEvents = false
        addGestureRecognizer(recognizer)
        magnificationGestureRecognizer = recognizer
    }

    @objc private func handleNativeMagnification(_ recognizer: NSMagnificationGestureRecognizer) {
        switch recognizer.state {
        case .began:
            magnificationBase = readingZoom
            readingGestureID += 1
            finishingGesture = false
            let location = recognizer.location(in: self)
            gestureAnchor = CGPoint(x: location.x, y: isFlipped ? location.y : bounds.height - location.y)
            applyMagnification(from: recognizer)
        case .changed:
            applyMagnification(from: recognizer)
        case .ended:
            finishingGesture = true
            applyMagnification(from: recognizer)
            gestureAnchor = nil
        case .cancelled:
            finishingGesture = true
            applyPinch(delta: lastPinchDelta)
            gestureAnchor = nil
        default:
            break
        }
    }

    private func applyMagnification(from recognizer: NSMagnificationGestureRecognizer) {
        lastPinchDelta = recognizer.magnification
        applyPinch(delta: lastPinchDelta)
    }

    private func applyPinch(delta: CGFloat) {
        guard let point = gestureAnchor, delta.isFinite else { return }
        pinchSample += 1
        userZoomRevision &+= 1
        let sample = pinchSample
        let finished = finishingGesture
        let script = "window.requestPinchZoom?.(\(magnificationBase), \(delta), {x: \(point.x), y: \(point.y), gesture: \(readingGestureID), finished: \(finished)})"
        evaluateJavaScript(script) { [weak self] result, _ in
            guard let self, self.pinchSample == sample, let level = result as? NSNumber else { return }
            self.userZoomRevision &+= 1
            self.syncingPinchResult = true
            self.readingZoom = min(3, max(0.5, CGFloat(level.doubleValue)))
            self.syncingPinchResult = false
            if finished { self.resolvedAppearancePreferences.zoomLevel = self.readingZoom }
        }
    }
}
