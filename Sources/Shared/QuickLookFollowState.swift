import Foundation

/// Strictly typed bridge status decoded from the Quick Look Follow/selection probe (Q22-13).
/// Rejects missing or non-boolean fields (such as string `"true"`, `NSNull`, or numeric values)
/// so malformed bridge replies never falsely admit a destructive refresh during active selection/copy.
struct QuickLookFollowStatus: Equatable {
    let active: Bool?
    let paused: Bool
    let selected: Bool
    let copying: Bool

    init(active: Bool? = nil, paused: Bool, selected: Bool, copying: Bool) {
        self.active = active
        self.paused = paused
        self.selected = selected
        self.copying = copying
    }

    var hasSelectionOrCopy: Bool { selected || copying }

    private static func strictBool(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        guard CFGetTypeID(raw as CFTypeRef) == CFBooleanGetTypeID(), let b = raw as? Bool else {
            return nil
        }
        return b
    }

    static func decode(_ raw: Any?, requirePaused: Bool = true) -> QuickLookFollowStatus? {
        guard let dict = raw as? [String: Any] else { return nil }
        let activeValue: Bool?
        if let rawActive = dict["active"] {
            guard let b = strictBool(rawActive) else { return nil }
            activeValue = b
        } else {
            activeValue = nil
        }
        let pausedValue: Bool
        if let rawPaused = dict["paused"] {
            guard let b = strictBool(rawPaused) else { return nil }
            pausedValue = b
        } else if requirePaused {
            return nil
        } else {
            pausedValue = false
        }
        guard let selectedValue = strictBool(dict["selected"]),
              let copyingValue = strictBool(dict["copying"]) else {
            return nil
        }
        return QuickLookFollowStatus(active: activeValue, paused: pausedValue, selected: selectedValue, copying: copyingValue)
    }
}

/// Refresh policy shared by file metadata and content reads; contains no paths/text.
struct QuickLookFollowState {
    var enabled = false
    var paused = false
    private(set) var suspended = false
    private var failures = 0
    private var consecutiveStatusFailures = 0
    static let maxConsecutiveStatusFailures = 3
    var interval: TimeInterval { enabled ? 0.5 : 2 }

    /// Paused and the file has changed since the preview last showed it.
    private(set) var linesWaiting = false
    private(set) var session = UUID()

    mutating func markLinesWaiting(in session: UUID) -> Bool {
        guard self.session == session, buttonLook == .paused, !linesWaiting else { return false }
        linesWaiting = true
        return true
    }

    mutating func previewDidRender() { linesWaiting = false }

    enum ButtonLook: Equatable { case off, following, paused }
    var buttonLook: ButtonLook { !enabled ? .off : paused ? .paused : .following }
    enum ButtonClick: Equatable { case start, stop, resume }
    /// One click turns Follow on, stops a running Follow and resumes a paused one;
    /// a double click always stops it.
    func buttonClick(clickCount: Int) -> ButtonClick {
        if clickCount >= 2 { return .stop }
        switch buttonLook { case .off: return .start; case .following: return .stop; case .paused: return .resume }
    }

    mutating func start() {
        session = UUID()
        enabled = true; paused = false; linesWaiting = false
        consecutiveStatusFailures = 0
        succeeded()
    }
    mutating func stop() { enabled = false; paused = false; linesWaiting = false; consecutiveStatusFailures = 0 }
    mutating func reset() { self = Self() }
    mutating func succeeded() { failures = 0; consecutiveStatusFailures = 0; suspended = false }
    mutating func statusProbeSucceeded() { consecutiveStatusFailures = 0 }
    /// Tracks consecutive Follow status JS evaluation timeouts/errors per session (Q16-10).
    /// Keeps transient misses harmless and suspends Follow once the finite threshold is reached.
    mutating func recordStatusProbeFailure(in session: UUID) -> Bool {
        guard enabled, self.session == session else { return false }
        consecutiveStatusFailures += 1
        guard consecutiveStatusFailures >= Self.maxConsecutiveStatusFailures else { return false }
        stop()
        suspended = true
        return true
    }
    /// Report once after bounded retries; normal refresh reports its first failure.
    /// Explicit manual retries (`manual: true`) always report their failure so the user
    /// keeps an actionable recovery and feedback entry even after prior auto-poll suppression (S5-15).
    /// When `distinctFromSuppressed` is true, a genuinely different failure after a dismissed
    /// error breaks suppression instead of staying silently hidden (Q18-13).
    mutating func failedAttempt(manual: Bool = false, distinctFromSuppressed: Bool = false) -> Bool {
        if manual {
            failures += 1
            stop(); suspended = true
            return true
        }
        if suspended {
            guard distinctFromSuppressed else { return false }
            suspended = false
            failures = 0
        }
        failures += 1
        guard !enabled || failures >= 3 else { return false }
        stop(); suspended = true
        return true
    }
}
