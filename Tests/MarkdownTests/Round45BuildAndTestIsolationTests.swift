import Foundation
import XCTest

final class Round45BuildAndTestIsolationTests: XCTestCase {
    // MARK: - F-18 (P2): Recoverable XCTest isolation setup errors throw cleanly without trapping or installing live defaults

    func testF18_TestEnvironmentIsolationGuardThrowsCleanlyOnDirectoryAndDefaultsFailuresWithoutMutatingProviders() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-r45-f18-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let savedJobsDir = FeedbackAttachmentJob.directoryOverride
        let savedSpillDir = FeedbackMaterialWindow.spillDirectoryForTesting
        let savedLedger = QuickLookRegistration.defaultLedgerURLForTesting

        // 1. Directory creation failure (parent is a regular file, not a directory) throws cleanly without trapping!
        let blockingFile = tmp.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile)
        XCTAssertThrowsError(
            try TestEnvironmentIsolationGuard(label: "f18-dir-fail", baseDirectory: blockingFile)
        ) { err in
            guard case TestEnvironmentIsolationGuard.IsolationSetupError.directoryCreationFailed = err else {
                XCTFail("F-18: Expected directoryCreationFailed, got \(err)")
                return
            }
        }
        XCTAssertEqual(FeedbackAttachmentJob.directoryOverride, savedJobsDir, "F-18: Providers must stay untouched on failed directory creation")
        XCTAssertEqual(FeedbackMaterialWindow.spillDirectoryForTesting, savedSpillDir)
        XCTAssertEqual(QuickLookRegistration.defaultLedgerURLForTesting, savedLedger)

        // 2. Unavailable UserDefaults suite throws cleanly without falling back to UserDefaults.standard or leaking temp dir!
        let beforeEntries = Set((try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? [])
        XCTAssertThrowsError(
            try TestEnvironmentIsolationGuard(
                label: "f18-defaults-fail",
                baseDirectory: tmp,
                defaultsFactory: { _ in nil }
            )
        ) { err in
            guard case TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable = err else {
                XCTFail("F-18: Expected defaultsSuiteUnavailable, got \(err)")
                return
            }
        }
        let afterEntries = Set((try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? [])
        XCTAssertEqual(beforeEntries, afterEntries, "F-18: Failed defaults allocation must clean up temp directory")
        XCTAssertEqual(FeedbackAttachmentJob.directoryOverride, savedJobsDir, "F-18: Providers must stay untouched on failed defaults allocation")
        XCTAssertEqual(FeedbackMaterialWindow.spillDirectoryForTesting, savedSpillDir)
        XCTAssertEqual(QuickLookRegistration.defaultLedgerURLForTesting, savedLedger)

        // 3. Valid allocation succeeds, installs isolated providers, and restores cleanly on tearDown!
        let guardIso = try TestEnvironmentIsolationGuard(label: "f18-ok", baseDirectory: tmp)
        XCTAssertEqual(FeedbackAttachmentJob.directoryOverride, guardIso.attachmentJobsDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: guardIso.rootDirectory.path))
        guardIso.tearDown()
        XCTAssertEqual(FeedbackAttachmentJob.directoryOverride, savedJobsDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: guardIso.rootDirectory.path))
    }
}
