import AppKit
import ApplicationServices
import Foundation
import Security

// Development-only, read-only probe. Never creates an event tap, requests trust,
// performs an AX action, or registers persistence. It is not embedded in the app.
func report(_ values: [String: Any], exitCode: Int32) -> Never {
    var output = values
    output["mode"] = "read-only-probe"
    output["interceptionEnabled"] = false
    if let data = try? JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
    exit(exitCode)
}

let trusted = AXIsProcessTrusted()
let args = CommandLine.arguments
if !args.contains("--probe") {
    report(["permissionGranted": trusted, "status": "permission-status"], exitCode: 0)
}
guard trusted else {
    report(["permissionGranted": false, "status": "permission-required"], exitCode: 3)
}
guard let appIndex = args.firstIndex(of: "--app"), args.indices.contains(appIndex + 1),
      args[appIndex + 1].hasPrefix("/") else {
    report(["status": "absolute-app-path-required"], exitCode: 2)
}
let appURL = URL(fileURLWithPath: args[appIndex + 1]).standardizedFileURL.resolvingSymlinksInPath()
guard Bundle(url: appURL)?.bundleIdentifier == "com.xykong.Markdown" else {
    report(["status": "invalid-app"], exitCode: 2)
}
let expectedExecutable = appURL.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview")
    .standardizedFileURL.resolvingSymlinksInPath()

func attributeWithStatus(_ element: AXUIElement, _ name: CFString) -> (value: CFTypeRef?, error: AXError) {
    var result: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, name, &result)
    return (err == .success ? result : nil, err)
}

func isFatalAXReadError(_ err: AXError) -> Bool {
    err != .success && err != .attributeUnsupported && err != .noValue
}

func authenticatedProcess(_ pid: pid_t) -> (valid: Bool, identifier: String, expected: Bool) {
    var code: SecCode?
    let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
    guard SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(rawValue: 0), &code) == errSecSuccess,
          let code,
          SecCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess else {
        return (false, "", false)
    }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, SecCSFlags(rawValue: 0), &staticCode) == errSecSuccess,
          let staticCode else { return (false, "", false) }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dictionary = info as? [String: Any] else { return (false, "", false) }
    let identifier = dictionary[kSecCodeInfoIdentifier as String] as? String ?? ""
    let executable = (dictionary[kSecCodeInfoMainExecutable as String] as? URL)?
        .standardizedFileURL.resolvingSymlinksInPath()
    return (true, identifier, executable == expectedExecutable)
}

// Allow a developer to switch back to Finder after starting the command. No
// window is activated by this probe, and waiting is explicitly bounded.
var waitSeconds = 0.0
if let index = args.firstIndex(of: "--wait-seconds"), args.indices.contains(index + 1),
   let value = Double(args[index + 1]), value.isFinite {
    waitSeconds = min(15, max(0, value))
}
// QS-13: Measure the Finder-wait budget using a monotonic clock so wall-clock jumps never extend or truncate the wait.
_ = QuickLookShortcutProbeScanner.waitForFinderFrontmost(
    timeoutSeconds: waitSeconds,
    pollIntervalSeconds: 0.05,
    isFinderFrontmost: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" },
    sleepFor: { step in
        RunLoop.current.run(until: Date().addingTimeInterval(step))
    }
)
guard let finder = NSWorkspace.shared.frontmostApplication, finder.bundleIdentifier == "com.apple.finder" else {
    report(["permissionGranted": true, "finderFrontmost": false, "status": "finder-not-frontmost"], exitCode: 4)
}
let finderAX = AXUIElementCreateApplication(finder.processIdentifier)
AXUIElementSetMessagingTimeout(finderAX, 0.1)
let initialWindowQuery = attributeWithStatus(finderAX, kAXFocusedWindowAttribute as CFString)
let hasValidAXWindow = initialWindowQuery.value.map { CFGetTypeID($0) == AXUIElementGetTypeID() } ?? false
switch QuickLookShortcutProbeScanner.classifyInitialFocusedWindow(
    errorCode: initialWindowQuery.error.rawValue,
    hasAXElementValue: hasValidAXWindow
) {
case .inconclusiveReadError(let code):
    report([
        "permissionGranted": true,
        "finderFrontmost": true,
        "incompleteScan": true,
        "axErrorCount": 1,
        "axErrorCode": code,
        "status": "inconclusive-scan",
    ], exitCode: 5)
case .inconclusiveUnexpectedType:
    report([
        "permissionGranted": true,
        "finderFrontmost": true,
        "incompleteScan": true,
        "axErrorCount": 1,
        "status": "inconclusive-scan",
    ], exitCode: 5)
case .noFocusedWindow:
    report([
        "permissionGranted": true,
        "finderFrontmost": true,
        "focusedWindow": false,
        "status": "no-focused-window",
    ], exitCode: 4)
case .proceed:
    break
}
guard let rawWindow = initialWindowQuery.value else {
    report(["permissionGranted": true, "finderFrontmost": true, "incompleteScan": true, "axErrorCount": 1, "status": "inconclusive-scan"], exitCode: 5)
}
let window = unsafeBitCast(rawWindow, to: AXUIElement.self)
var elementsByID: [Int: AXUIElement] = [0: window]
var nextElementID = 1
// QS-13: Measure the 1-second AX scan budget using a monotonic clock immune to wall-clock shifts.
let scanBudget = QuickLookShortcutProbeScanner.MonotonicBudget(durationSeconds: 1.0)

let scanReport = QuickLookShortcutProbeScanner.scanWithBudget(
    rootID: 0,
    maxNodes: 256,
    maxDepth: 10,
    finderPID: finder.processIdentifier,
    permissionGranted: trusted,
    isDeadlineExceeded: { scanBudget.isExpired },
    checkFocus: {
        guard let currentFront = NSWorkspace.shared.frontmostApplication,
              currentFront.bundleIdentifier == "com.apple.finder",
              currentFront.processIdentifier == finder.processIdentifier else {
            return .changed
        }
        let focused = attributeWithStatus(finderAX, kAXFocusedWindowAttribute as CFString)
        if focused.error == .noValue || focused.error == .attributeUnsupported {
            return .changed
        }
        guard focused.error == .success,
              let currentWin = focused.value,
              CFGetTypeID(currentWin) == AXUIElementGetTypeID() else {
            return .readFailure
        }
        return CFEqual(currentWin, window) ? .unchanged : .changed
    },
    inspectNode: { nodeID, budget in
        guard let element = elementsByID[nodeID] else {
            return QuickLookShortcutProbeScanner.NodeResult(axErrorOccurred: true)
        }
        if scanBudget.isExpired {
            return QuickLookShortcutProbeScanner.NodeResult()
        }
        AXUIElementSetMessagingTimeout(element, 0.1)
        let roleQuery = attributeWithStatus(element, kAXRoleAttribute as CFString)
        let decodedRole = QuickLookShortcutProbeScanner.decodeStringAttribute(
            errorCode: roleQuery.error.rawValue,
            rawValue: roleQuery.value
        )
        let roleErr = decodedRole.axError
        if scanBudget.isExpired {
            return QuickLookShortcutProbeScanner.NodeResult(axErrorOccurred: roleErr)
        }
        let idQuery = attributeWithStatus(element, kAXIdentifierAttribute as CFString)
        let decodedID = QuickLookShortcutProbeScanner.decodeStringAttribute(
            errorCode: idQuery.error.rawValue,
            rawValue: idQuery.value
        )
        var nodeErr = roleErr || decodedID.axError

        let role = decodedRole.value
        let identifier = decodedID.value
        if scanBudget.isExpired {
            return QuickLookShortcutProbeScanner.NodeResult(
                role: role,
                identifier: identifier,
                axErrorOccurred: nodeErr
            )
        }
        var hasPress = false
        var pidResult: pid_t? = nil
        if QuickLookShortcutIdentity.viewID(from: identifier) != nil {
            var actions: CFArray?
            let actionsErr = AXUIElementCopyActionNames(element, &actions)
            let decodedActions = QuickLookShortcutProbeScanner.decodeActionNames(
                errorCode: actionsErr.rawValue,
                rawActions: actions
            )
            if decodedActions.axError { nodeErr = true }
            hasPress = !decodedActions.axError && decodedActions.actions.contains(kAXPressAction as String)
            if scanBudget.isExpired {
                return QuickLookShortcutProbeScanner.NodeResult(
                    role: role,
                    identifier: identifier,
                    hasPressAction: hasPress,
                    axErrorOccurred: nodeErr
                )
            }
            var pid: pid_t = 0
            let pidErr = AXUIElementGetPid(element, &pid)
            if pidErr == .success {
                pidResult = pid
            } else {
                nodeErr = true
            }
        }
        if scanBudget.isExpired {
            return QuickLookShortcutProbeScanner.NodeResult(
                role: role,
                identifier: identifier,
                hasPressAction: hasPress,
                pid: pidResult,
                axErrorOccurred: nodeErr
            )
        }

        // Query AXChildren count first and materialize ONLY up to `budget.remainingChildCapacity`
        // handles (and zero handles at depth cap) so huge Finder lists never retain thousands of
        // discarded elements or overrun the probe deadline (Q25-13), while requiring a complete
        // `.success` typed slice whenever `childCount > 0` (Q26-14).
        var childIDs: [Int] = []
        var childCount: CFIndex = 0
        let countErr = AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &childCount)
        if scanBudget.isExpired {
            // Q34-17: Compute any truncation flags already established by the completed count and
            // remaining budget without issuing another AX read when the deadline expires here.
            let countSummary = QuickLookShortcutProbeScanner.evaluateChildCountWithoutFetching(
                countErrorCode: countErr.rawValue,
                childCount: Int(childCount),
                budget: budget
            )
            return QuickLookShortcutProbeScanner.NodeResult(
                role: role,
                identifier: identifier,
                hasPressAction: hasPress,
                pid: pidResult,
                childrenTruncatedByNodeCap: countSummary.truncatedByNodeCap,
                childrenTruncatedByDepthCap: countSummary.truncatedByDepthCap,
                childrenEnumerationFailed: countSummary.axErrorOccurred,
                axErrorOccurred: nodeErr || countSummary.axErrorOccurred
            )
        }
        let resolvedChildren = QuickLookShortcutProbeScanner.resolveChildrenSlice(
            countErrorCode: countErr.rawValue,
            childCount: Int(childCount),
            budget: budget,
            fetchSlice: { toFetch -> (errorCode: Int32, elements: [AXUIElement]?) in
                if scanBudget.isExpired {
                    return (AXError.cannotComplete.rawValue, nil)
                }
                var values: CFArray?
                let sliceErr = AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, toFetch, &values)
                return (sliceErr.rawValue, values as? [AXUIElement])
            }
        )
        let truncatedByNodeCap = resolvedChildren.truncatedByNodeCap
        let truncatedByDepthCap = resolvedChildren.truncatedByDepthCap
        if resolvedChildren.axErrorOccurred {
            nodeErr = true
        } else {
            childIDs.reserveCapacity(resolvedChildren.children.count)
            for child in resolvedChildren.children {
                let cid = nextElementID
                nextElementID += 1
                elementsByID[cid] = child
                childIDs.append(cid)
            }
        }
        return QuickLookShortcutProbeScanner.NodeResult(
            role: role,
            identifier: identifier,
            hasPressAction: hasPress,
            pid: pidResult,
            children: childIDs,
            childrenTruncatedByNodeCap: truncatedByNodeCap,
            childrenTruncatedByDepthCap: truncatedByDepthCap,
            childrenEnumerationFailed: resolvedChildren.axErrorOccurred,
            axErrorOccurred: nodeErr
        )
    },
    authenticatePID: authenticatedProcess
)

report(["permissionGranted": true, "finderFrontmost": true, "focusedWindow": true,
        "visitedNodes": scanReport.visitedNodes,
        "candidateCount": scanReport.candidateCount,
        "hostOwnedCandidateCount": scanReport.hostOwnedCandidateCount,
        "authenticatedCandidateCount": scanReport.authenticatedCandidateCount,
        "incompleteScan": scanReport.incompleteScan,
        "truncatedByNodeCap": scanReport.truncatedByNodeCap,
        "truncatedByDepthCap": scanReport.truncatedByDepthCap,
        "truncatedByDeadline": scanReport.truncatedByDeadline,
        "axErrorCount": scanReport.axErrorCount,
        "focusChanged": scanReport.focusChanged,
        "status": scanReport.status],
       exitCode: scanReport.exitCode)
