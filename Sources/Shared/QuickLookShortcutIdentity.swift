import Foundation

struct QuickLookShortcutEvidence {
    var permissionGranted: Bool
    var finderFrontmost: Bool
    var focusedWindow: Bool
    var identifier: String
    var buttonRole: Bool
    var pressAction: Bool
    var extensionSignatureValid: Bool
    var extensionIdentifier: String
    var expectedExecutable: Bool
}

enum QuickLookShortcutIdentity {
    static let prefix = "com.xykong.Markdown.QuickLook.search."

    static func identifier(for viewID: UUID) -> String { prefix + viewID.uuidString }

    static func viewID(from identifier: String) -> UUID? {
        guard identifier.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(identifier.dropFirst(prefix.count)))
    }

    static func isEligible(_ evidence: QuickLookShortcutEvidence) -> Bool {
        evidence.permissionGranted && evidence.finderFrontmost && evidence.focusedWindow
            && viewID(from: evidence.identifier) != nil && evidence.buttonRole
            && evidence.pressAction && evidence.extensionSignatureValid
            && evidence.extensionIdentifier == "com.xykong.Markdown.QuickLook"
            && evidence.expectedExecutable
    }
}

/// Pure, testable BFS scan evaluator for `ShortcutProbe` so partial scans (node cap, depth cap,
/// deadline exhaustion, AX read errors, or mid-scan Finder/window focus shifts) return
/// `inconclusive-scan` instead of overstating a verified unique target (Q22-53).
enum QuickLookShortcutProbeScanner {
    /// Monotonic elapsed-time budget immune to forward/backward wall-clock adjustments (QS-13).
    struct MonotonicBudget {
        let now: () -> UInt64
        let deadlineNanos: UInt64

        init(durationSeconds: Double, now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
            self.now = now
            let clamped = (durationSeconds.isFinite && durationSeconds > 0) ? durationSeconds : 0
            let delta = UInt64(clamped * 1_000_000_000.0)
            let start = now()
            let (sum, overflow) = start.addingReportingOverflow(delta)
            self.deadlineNanos = overflow ? UInt64.max : sum
        }

        var isExpired: Bool {
            now() >= deadlineNanos
        }

        var remainingSeconds: TimeInterval {
            let current = now()
            guard current < deadlineNanos else { return 0 }
            return TimeInterval(deadlineNanos - current) / 1_000_000_000.0
        }
    }

    /// Waits up to `timeoutSeconds` of monotonic elapsed time for Finder to become frontmost,
    /// checking the remaining budget before every probe and bounding each sleep tick (QS-13).
    @discardableResult
    static func waitForFinderFrontmost(
        timeoutSeconds: Double,
        pollIntervalSeconds: Double = 0.05,
        now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        isFinderFrontmost: () -> Bool,
        sleepFor: (TimeInterval) -> Void
    ) -> Bool {
        let budget = MonotonicBudget(durationSeconds: timeoutSeconds, now: now)
        while budget.remainingSeconds > 0 {
            if isFinderFrontmost() {
                return true
            }
            let remaining = budget.remainingSeconds
            if remaining <= 0 {
                return false
            }
            sleepFor(min(max(0.001, pollIntervalSeconds), remaining))
        }
        return false
    }

    struct NodeResult {
        var role: String = ""
        var identifier: String = ""
        var hasPressAction: Bool = false
        var pid: pid_t? = nil
        var children: [Int] = []
        /// Set by budget-aware adapters when additional children existed beyond the requested slice (Q25-13).
        var childrenTruncatedByNodeCap: Bool = false
        /// Set by budget-aware adapters when `atDepthCap == true` and at least one child exists without materializing handles (Q25-13).
        var childrenTruncatedByDepthCap: Bool = false
        /// Set when AX child enumeration failed or returned a short slice so partial traversal is marked incomplete (Q29-28).
        var childrenEnumerationFailed: Bool = false
        var axErrorOccurred: Bool = false
    }

    struct NodeBudget: Equatable {
        let remainingChildCapacity: Int
        let atDepthCap: Bool
    }

    struct ScanReport: Equatable {
        let visitedNodes: Int
        let candidateCount: Int
        let hostOwnedCandidateCount: Int
        let authenticatedCandidateCount: Int
        let incompleteScan: Bool
        let truncatedByNodeCap: Bool
        let truncatedByDepthCap: Bool
        let truncatedByDeadline: Bool
        let axErrorCount: Int
        let focusChanged: Bool
        let status: String
        let exitCode: Int32
    }

    /// Classification of the initial `kAXFocusedWindowAttribute` lookup so an AX timeout or
    /// read failure (`.cannotComplete`) is never misreported as `focusedWindow: false` (Q24-14).
    enum InitialFocusedWindowDecision: Equatable {
        case proceed
        case noFocusedWindow
        case inconclusiveReadError(axErrorCode: Int32)
        case inconclusiveUnexpectedType
    }

    static func classifyInitialFocusedWindow(
        errorCode: Int32,
        hasAXElementValue: Bool
    ) -> InitialFocusedWindowDecision {
        // AXError raw values: success = 0, attributeUnsupported = -25205, noValue = -25212.
        let isAbsenceError = (errorCode == -25212 || errorCode == -25205)
        if errorCode != 0 && !isAbsenceError {
            return .inconclusiveReadError(axErrorCode: errorCode)
        }
        if errorCode == 0 {
            return hasAXElementValue ? .proceed : .inconclusiveUnexpectedType
        }
        return .noFocusedWindow
    }

    /// QS-18: Validates string-typed AX attributes (`kAXRoleAttribute`, `kAXIdentifierAttribute`)
    /// so `.success` with a missing or non-string value flags an AX error (`inconclusive-scan`,
    /// exit 5) instead of silently collapsing to `""`, while `.attributeUnsupported` (-25205) and
    /// `.noValue` (-25212) remain clean absence.
    static func decodeStringAttribute(
        errorCode: Int32,
        rawValue: Any?
    ) -> (value: String, axError: Bool) {
        let isAbsenceError = (errorCode == -25212 || errorCode == -25205)
        if errorCode != 0 {
            return ("", !isAbsenceError)
        }
        if let str = rawValue as? String {
            return (str, false)
        }
        return ("", true)
    }

    /// QS-18: Validates `AXUIElementCopyActionNames` output so `.success` with a malformed or
    /// non-string-array payload flags an AX error instead of silently disabling press support.
    static func decodeActionNames(
        errorCode: Int32,
        rawActions: Any?
    ) -> (actions: [String], axError: Bool) {
        let isAbsenceError = (errorCode == -25212 || errorCode == -25205)
        if errorCode != 0 {
            return ([], !isAbsenceError)
        }
        if let list = rawActions as? [String] {
            return (list, false)
        }
        return ([], true)
    }

    /// Evaluates already-known truncation or error flags from `AXUIElementGetAttributeValueCount`
    /// without issuing any further Accessibility calls — used both by `resolveChildrenSlice` and
    /// when a deadline expires immediately after child counting returns (Q34-17).
    static func evaluateChildCountWithoutFetching(
        countErrorCode: Int32,
        childCount: Int,
        budget: NodeBudget
    ) -> (truncatedByNodeCap: Bool, truncatedByDepthCap: Bool, axErrorOccurred: Bool, toFetch: Int) {
        let axSuccess: Int32 = 0
        let axAttributeUnsupported: Int32 = -25205
        let axNoValue: Int32 = -25212

        if countErrorCode != axSuccess {
            let benignAbsence = (countErrorCode == axAttributeUnsupported || countErrorCode == axNoValue)
            return (false, false, !benignAbsence, 0)
        }
        if childCount < 0 {
            return (false, false, true, 0)
        }
        if childCount == 0 {
            return (false, false, false, 0)
        }
        if budget.atDepthCap {
            return (false, true, false, 0)
        }
        if budget.remainingChildCapacity <= 0 {
            return (true, false, false, 0)
        }
        let toFetch = min(childCount, budget.remainingChildCapacity)
        return (childCount > toFetch, false, false, toFetch)
    }

    /// Evaluates the bounded `AXChildren` count + slice fetch for a single Accessibility node.
    /// Zero children (`count == 0`) or absent `AXChildren` on the initial count check are normal
    /// leaf cases; once a positive child count is observed, requires a `.success` (0) slice returning
    /// a typed array of exact length `toFetch`, otherwise marks `axErrorOccurred = true` so the scan
    /// yields `inconclusive-scan` (exit 5) instead of a false definitive verdict (Q26-14).
    static func resolveChildrenSlice<Element>(
        countErrorCode: Int32,
        childCount: Int,
        budget: NodeBudget,
        fetchSlice: (_ count: Int) -> (errorCode: Int32, elements: [Element]?)
    ) -> (children: [Element], truncatedByNodeCap: Bool, truncatedByDepthCap: Bool, axErrorOccurred: Bool) {
        let axSuccess: Int32 = 0
        let summary = evaluateChildCountWithoutFetching(
            countErrorCode: countErrorCode,
            childCount: childCount,
            budget: budget
        )
        guard summary.toFetch > 0 else {
            return ([], summary.truncatedByNodeCap, summary.truncatedByDepthCap, summary.axErrorOccurred)
        }
        let slice = fetchSlice(summary.toFetch)
        guard slice.errorCode == axSuccess,
              let elements = slice.elements,
              elements.count == summary.toFetch else {
            return ([], summary.truncatedByNodeCap, false, true)
        }
        return (elements, summary.truncatedByNodeCap, false, false)
    }

    static func scan(
        rootID: Int,
        maxNodes: Int = 256,
        maxDepth: Int = 10,
        finderPID: pid_t,
        permissionGranted: Bool,
        isDeadlineExceeded: () -> Bool,
        isFocusUnchanged: () -> Bool,
        inspectNode: (Int) -> NodeResult,
        authenticatePID: (pid_t) -> (valid: Bool, identifier: String, expected: Bool)
    ) -> ScanReport {
        scanWithBudget(
            rootID: rootID,
            maxNodes: maxNodes,
            maxDepth: maxDepth,
            finderPID: finderPID,
            permissionGranted: permissionGranted,
            isDeadlineExceeded: isDeadlineExceeded,
            isFocusUnchanged: isFocusUnchanged,
            inspectNode: { nodeID, _ in inspectNode(nodeID) },
            authenticatePID: authenticatePID
        )
    }

    /// Q30-21: Distinguishes confirmed focus loss from an AX focus-window read failure so a
    /// timed-out focus check is recorded as an AX error instead of a Finder focus change.
    enum FocusCheckResult: Equatable {
        case unchanged
        case changed
        case readFailure
    }

    static func scanWithBudget(
        rootID: Int,
        maxNodes: Int = 256,
        maxDepth: Int = 10,
        finderPID: pid_t,
        permissionGranted: Bool,
        isDeadlineExceeded: () -> Bool,
        isFocusUnchanged: () -> Bool,
        inspectNode: (Int, NodeBudget) -> NodeResult,
        authenticatePID: (pid_t) -> (valid: Bool, identifier: String, expected: Bool)
    ) -> ScanReport {
        scanWithBudget(
            rootID: rootID,
            maxNodes: maxNodes,
            maxDepth: maxDepth,
            finderPID: finderPID,
            permissionGranted: permissionGranted,
            isDeadlineExceeded: isDeadlineExceeded,
            checkFocus: { isFocusUnchanged() ? .unchanged : .changed },
            inspectNode: inspectNode,
            authenticatePID: authenticatePID
        )
    }

    static func scanWithBudget(
        rootID: Int,
        maxNodes: Int = 256,
        maxDepth: Int = 10,
        finderPID: pid_t,
        permissionGranted: Bool,
        isDeadlineExceeded: () -> Bool,
        checkFocus: () -> FocusCheckResult,
        inspectNode: (Int, NodeBudget) -> NodeResult,
        authenticatePID: (pid_t) -> (valid: Bool, identifier: String, expected: Bool)
    ) -> ScanReport {
        var queue: [(id: Int, depth: Int)] = [(rootID, 0)]
        var visited = 0
        var candidates = 0
        var authenticated = 0
        var hostOwned = 0
        var truncatedByNodeCap = false
        var truncatedByDepthCap = false
        var truncatedByDeadline = false
        var childrenEnumerationFailed = false
        var axErrorCount = 0
        var focusChanged = false
        var focusReadFailed = false

        while visited < queue.count {
            if isDeadlineExceeded() {
                truncatedByDeadline = true
                break
            }
            switch checkFocus() {
            case .unchanged:
                break
            case .changed:
                focusChanged = true
            case .readFailure:
                focusReadFailed = true
                axErrorCount += 1
            }
            if focusChanged || focusReadFailed {
                break
            }
            // Q32-09: Stop before starting any node inspection if `checkFocus()` consumed the remaining deadline!
            if isDeadlineExceeded() {
                truncatedByDeadline = true
                break
            }
            if visited >= maxNodes {
                truncatedByNodeCap = true
                break
            }
            let (nodeID, depth) = queue[visited]
            visited += 1

            let budget = NodeBudget(
                remainingChildCapacity: max(0, maxNodes - queue.count),
                atDepthCap: depth >= maxDepth
            )
            let info = inspectNode(nodeID, budget)
            // Q31-16 & Q33-15: Record AX read errors AND child truncation/enumeration flags from
            // the completed inspection BEFORE exiting on deadline expiration so `truncatedByNodeCap`
            // and `truncatedByDepthCap` are never dropped when both limits fire together.
            if info.axErrorOccurred {
                axErrorCount += 1
            }
            if info.childrenTruncatedByDepthCap {
                truncatedByDepthCap = true
            }
            if info.childrenTruncatedByNodeCap {
                truncatedByNodeCap = true
            }
            if info.childrenEnumerationFailed {
                childrenEnumerationFailed = true
            }
            if isDeadlineExceeded() {
                truncatedByDeadline = true
                break
            }

            if QuickLookShortcutIdentity.viewID(from: info.identifier) != nil {
                candidates += 1
                if let pid = info.pid {
                    if pid == finderPID { hostOwned += 1 }
                    let signature = authenticatePID(pid)
                    if isDeadlineExceeded() {
                        truncatedByDeadline = true
                        break
                    }
                    let evidence = QuickLookShortcutEvidence(
                        permissionGranted: permissionGranted,
                        finderFrontmost: true,
                        focusedWindow: true,
                        identifier: info.identifier,
                        buttonRole: info.role == "AXButton",
                        pressAction: info.hasPressAction,
                        extensionSignatureValid: signature.valid,
                        extensionIdentifier: signature.identifier,
                        expectedExecutable: signature.expected
                    )
                    if QuickLookShortcutIdentity.isEligible(evidence) {
                        authenticated += 1
                    }
                } else if !info.axErrorOccurred {
                    // Count a missing PID once: avoid double-counting when the adapter already
                    // flagged `axErrorOccurred` for the failed `AXUIElementGetPid` lookup (Q28-10).
                    axErrorCount += 1
                }
            }

            if !info.children.isEmpty {
                if depth >= maxDepth {
                    truncatedByDepthCap = true
                } else {
                    let remainingCapacity = max(0, maxNodes - queue.count)
                    if info.children.count > remainingCapacity {
                        truncatedByNodeCap = true
                    }
                    if remainingCapacity > 0 {
                        queue.append(contentsOf: info.children.prefix(remainingCapacity).map { ($0, depth + 1) })
                    }
                }
            }
        }

        // Q32-09: Never start a final focus query once the scan budget has already expired.
        if !focusChanged && !focusReadFailed && !truncatedByDeadline && !isDeadlineExceeded() {
            switch checkFocus() {
            case .unchanged:
                break
            case .changed:
                focusChanged = true
            case .readFailure:
                focusReadFailed = true
                axErrorCount += 1
            }
        }
        if !truncatedByDeadline && isDeadlineExceeded() {
            truncatedByDeadline = true
        }

        let stoppedWithUnvisitedNodes = visited < queue.count
        let incomplete = truncatedByNodeCap || truncatedByDepthCap || truncatedByDeadline || stoppedWithUnvisitedNodes || childrenEnumerationFailed
        let status: String
        let exitCode: Int32
        if incomplete || axErrorCount > 0 || focusChanged {
            status = "inconclusive-scan"
            exitCode = 5
        } else if authenticated == 1 {
            status = "verified-target"
            exitCode = 0
        } else {
            status = "target-not-verified"
            exitCode = 4
        }

        return ScanReport(
            visitedNodes: visited,
            candidateCount: candidates,
            hostOwnedCandidateCount: hostOwned,
            authenticatedCandidateCount: authenticated,
            incompleteScan: incomplete,
            truncatedByNodeCap: truncatedByNodeCap,
            truncatedByDepthCap: truncatedByDepthCap,
            truncatedByDeadline: truncatedByDeadline,
            axErrorCount: axErrorCount,
            focusChanged: focusChanged,
            status: status,
            exitCode: exitCode
        )
    }
}
