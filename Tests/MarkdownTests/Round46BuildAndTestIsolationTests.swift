import Foundation
import XCTest

final class Round46BuildAndTestIsolationTests: XCTestCase {
    // MARK: - F-10 (P1): Failed XCTest isolation setup tears down cleanly without trapping or touching live UserDefaults

    func testF10_NilIsolationTearDownHelperNoOpsWithoutTrappingOrMutatingLiveProviders() throws {
        let savedJobsDir = FeedbackAttachmentJob.directoryOverride
        let savedSpillDir = FeedbackMaterialWindow.spillDirectoryForTesting
        let savedLedger = QuickLookRegistration.defaultLedgerURLForTesting
        let savedLangProvider = DiagnosticEnvironment.defaultLanguageProvider

        // 1. Simulate failed setUpWithError() where TestEnvironmentIsolationGuard throws before assignment.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r46-f10-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        var partialGuard: TestEnvironmentIsolationGuard? = nil
        var setupError: Error?
        do {
            partialGuard = try TestEnvironmentIsolationGuard(
                label: "r46-f10-fail",
                baseDirectory: tmp,
                defaultsFactory: { _ in nil }
            )
        } catch {
            setupError = error
        }
        XCTAssertNotNil(setupError, "F-10: unavailable UserDefaults suite must throw")
        XCTAssertNil(partialGuard, "F-10: guard must remain nil on failed setup")

        var extraRan = false
        TestEnvironmentIsolationGuard.tearDownIfPresent(&partialGuard) { _ in
            extraRan = true
        }
        XCTAssertFalse(extraRan, "F-10: nil guard teardown must not invoke provider-dependent cleanup")
        XCTAssertNil(partialGuard)
        XCTAssertEqual(FeedbackAttachmentJob.directoryOverride, savedJobsDir)
        XCTAssertEqual(FeedbackMaterialWindow.spillDirectoryForTesting, savedSpillDir)
        XCTAssertEqual(QuickLookRegistration.defaultLedgerURLForTesting, savedLedger)
        XCTAssertEqual(DiagnosticEnvironment.defaultLanguageProvider(), savedLangProvider())

        // 2. Successful allocation tears down cleanly, invokes extraCleanup once, and clears reference.
        var activeGuard: TestEnvironmentIsolationGuard? = try TestEnvironmentIsolationGuard(
            label: "r46-f10-ok",
            baseDirectory: tmp
        )
        let createdRoot = try XCTUnwrap(activeGuard?.rootDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: createdRoot.path))
        var cleanedSuite: String?
        TestEnvironmentIsolationGuard.tearDownIfPresent(&activeGuard) { g in
            cleanedSuite = g.suiteName
        }
        XCTAssertNotNil(cleanedSuite)
        XCTAssertNil(activeGuard)
        XCTAssertFalse(FileManager.default.fileExists(atPath: createdRoot.path))
        XCTAssertEqual(FeedbackAttachmentJob.directoryOverride, savedJobsDir)
        XCTAssertEqual(FeedbackMaterialWindow.spillDirectoryForTesting, savedSpillDir)
        XCTAssertEqual(QuickLookRegistration.defaultLedgerURLForTesting, savedLedger)

        // 3. Repeated teardown call on now-nil guard is an idempotent no-op.
        TestEnvironmentIsolationGuard.tearDownIfPresent(&activeGuard) { _ in
            XCTFail("F-10: second tearDownIfPresent must be a no-op")
        }
    }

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
