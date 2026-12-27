import Darwin
import Foundation

// R44 F-28: Report ordinary assertion and optional-frame failures via structured errors and a clean
// non-zero exit (never `fatalError` or force unwraps that trap / trigger macOS CrashReporter).
private struct WindowPolicyTestFailure: Error {
    let message: String
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw WindowPolicyTestFailure(message: message)
    }
}

private func requireSome<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else {
        throw WindowPolicyTestFailure(message: message)
    }
    return value
}

private func runWindowPolicyChecks() throws {
    let env = ProcessInfo.processInfo.environment
    if env["FLUX_TEST_WINDOW_POLICY_INJECT_FAIL"] == "assert" {
        try require(false, "injected assertion failure")
    }
    let primary = CGRect(x: 0, y: 0, width: 1512, height: 949)
    let secondary = CGRect(x: 1512, y: -98, width: 1920, height: 1080)
    let size = CGSize(width: 900, height: 840)
    try require(TestWindowPolicy(environment: [:]) == .secondaryBackground, "default policy must be secondaryBackground")
    try require(TestWindowPolicy(environment: ["FLUX_TEST_WINDOW_POLICY": "invalid"]) == nil, "invalid policy must return nil")
    try require(!TestWindowPolicy.secondaryBackground.allowsFocus, "secondaryBackground must not allow focus")
    try require(TestWindowPolicy.secondaryForeground.allowsFocus, "secondaryForeground must allow focus")
    try require(TestWindowPolicy.secondaryBackground.frame(size: size, screens: [primary]) == nil, "single-screen secondaryBackground must return nil")
    try require(TestWindowPolicy.secondaryBackground.frame(size: CGSize(width: 2000, height: 1200), screens: [primary, secondary]) == nil, "oversized secondaryBackground must return nil")

    let maybeFrame: CGRect? = env["FLUX_TEST_WINDOW_POLICY_INJECT_FAIL"] == "missing-frame"
        ? nil
        : TestWindowPolicy.secondaryBackground.frame(size: size, screens: [primary, secondary])
    let frame = try requireSome(maybeFrame, "expected secondaryBackground frame on dual screen")
    try require(secondary.contains(frame), "secondary frame must lie within secondary display")
    try require(!primary.intersects(frame), "secondary frame must not intersect primary display")

    let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
    let leftFrame = try requireSome(
        TestWindowPolicy.secondaryBackground.frame(size: size, screens: [primary, left]),
        "expected left-secondary frame"
    )
    try require(left.contains(leftFrame), "left-secondary frame must lie within left display")

    let ciFrame = try requireSome(
        TestWindowPolicy.ciForeground.frame(size: size, screens: [primary]),
        "expected ciForeground frame on primary display"
    )
    try require(primary.contains(ciFrame), "ciForeground frame must lie within primary display")
}

do {
    try runWindowPolicyChecks()
    print("PASS test-window policy: defaults, focus, missing/oversized/left secondary, explicit CI")
} catch let err as WindowPolicyTestFailure {
    fputs("FAIL test-window policy: \(err.message)\n", stderr)
    exit(1)
} catch {
    fputs("FAIL test-window policy: \(error)\n", stderr)
    exit(1)
}
