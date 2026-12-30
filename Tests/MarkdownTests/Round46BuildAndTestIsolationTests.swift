import Foundation
import XCTest

final class Round46BuildAndTestIsolationTests: XCTestCase {
    // MARK: - F-10 (P1): Failed XCTest isolation setup tears down cleanly without trapping or touching live UserDefaults


    // MARK: - F-34 (P2): Recent-document integration probe watchdog terminates blocked main queue with exit 124

    func testF34_RecentDocumentProbeWatchdogTerminatesBlockedMainQueueDeterministically() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let historySource = repoRoot.appendingPathComponent("Sources/Shared/RecentDocumentHistory.swift")
        let probeSource = repoRoot.appendingPathComponent("Tests/RecentDocumentIntegration/main.swift")
        XCTAssertTrue(FileManager.default.fileExists(atPath: historySource.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: probeSource.path))

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r46-f34-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let binURL = tmp.appendingPathComponent("HistoryProbe")
        let compileRes = try runBoundedSubprocess(
            executable: "/usr/bin/swiftc",
            arguments: [historySource.path, probeSource.path, "-o", binURL.path],
            timeout: 45.0
        )
        XCTAssertFalse(compileRes.timedOut, "F-34: swiftc compile timed out")
        XCTAssertEqual(
            compileRes.terminationStatus,
            0,
            "F-34: failed compiling HistoryProbe: \(String(decoding: compileRes.stderr, as: UTF8.self))"
        )

        var probeEnv = ProcessInfo.processInfo.environment
        probeEnv["FLUX_RECENT_DOC_PROBE_TIMEOUT_SECONDS"] = "0.5"
        let start = Date()
        let runRes = try runBoundedSubprocess(
            executable: binURL.path,
            arguments: ["--system-only", "--test-block-main"],
            environment: probeEnv,
            timeout: 6.0
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertFalse(runRes.timedOut, "F-34: probe's own background watchdog must exit before outer timeout")
        XCTAssertEqual(
            runRes.terminationStatus,
            124,
            "F-34: blocked main queue must exit 124 via independent watchdog, stderr=\(String(decoding: runRes.stderr, as: UTF8.self))"
        )
        XCTAssertLessThan(elapsed, 4.0, "F-34: watchdog should terminate blocked probe promptly")
        XCTAssertTrue(
            String(decoding: runRes.stderr, as: UTF8.self).contains("timed out"),
            "F-34: watchdog stderr must explain timeout"
        )
    }
}
