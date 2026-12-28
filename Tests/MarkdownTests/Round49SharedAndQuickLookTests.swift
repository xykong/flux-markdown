import XCTest
@testable import FluxMarkdown

final class Round49SharedAndQuickLookTests: XCTestCase {

    // MARK: - F-01 (P3): Zero-budget and expired Finder waits never invoke isFinderFrontmost() after expiry

    func testF01_WaitForFinderFrontmostZeroAndExpiredBudgetSkipsPredicate() {
        var nowNanos: UInt64 = 10_000_000_000
        var probeCalls = 0
        var sleepCalls = 0

        for zeroOrNegative in [0.0, -1.0, .nan] {
            probeCalls = 0
            sleepCalls = 0
            let found = QuickLookShortcutProbeScanner.waitForFinderFrontmost(
                timeoutSeconds: zeroOrNegative,
                pollIntervalSeconds: 0.05,
                now: { nowNanos },
                isFinderFrontmost: {
                    probeCalls += 1
                    return true
                },
                sleepFor: { _ in
                    sleepCalls += 1
                }
            )
            XCTAssertFalse(found, "Budget \(zeroOrNegative) must return false immediately")
            XCTAssertEqual(probeCalls, 0, "Zero/non-positive budget \(zeroOrNegative) must not probe after expiry")
            XCTAssertEqual(sleepCalls, 0, "Zero/non-positive budget \(zeroOrNegative) must not sleep")
        }

        // Positive budget stops cleanly once elapsed time reaches the deadline without an extra post-expiry probe.
        probeCalls = 0
        var sleepTicks: [TimeInterval] = []
        let foundAfterExpiry = QuickLookShortcutProbeScanner.waitForFinderFrontmost(
            timeoutSeconds: 0.10,
            pollIntervalSeconds: 0.05,
            now: { nowNanos },
            isFinderFrontmost: {
                probeCalls += 1
                return false
            },
            sleepFor: { step in
                sleepTicks.append(step)
                nowNanos += UInt64(step * 1_000_000_000.0)
            }
        )
        XCTAssertFalse(foundAfterExpiry)
        XCTAssertEqual(probeCalls, 2, "Must only probe while monotonic budget remains positive (t=0 and t=0.05, not at t=0.10)")
        XCTAssertEqual(sleepTicks.count, 2)
        XCTAssertEqual(sleepTicks[0], 0.05, accuracy: 0.001)
        XCTAssertEqual(sleepTicks[1], 0.05, accuracy: 0.001)

        // Positive budget still succeeds immediately when Finder becomes frontmost before expiry.
        probeCalls = 0
        sleepTicks = []
        let foundBeforeExpiry = QuickLookShortcutProbeScanner.waitForFinderFrontmost(
            timeoutSeconds: 0.10,
            pollIntervalSeconds: 0.05,
            now: { nowNanos },
            isFinderFrontmost: {
                probeCalls += 1
                return probeCalls == 2
            },
            sleepFor: { step in
                sleepTicks.append(step)
                nowNanos += UInt64(step * 1_000_000_000.0)
            }
        )
        XCTAssertTrue(foundBeforeExpiry)
        XCTAssertEqual(probeCalls, 2)
        XCTAssertEqual(sleepTicks.count, 1)
    }
}
