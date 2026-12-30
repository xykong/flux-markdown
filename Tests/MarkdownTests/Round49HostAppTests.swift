import AppKit
import Foundation
import XCTest

final class Round49HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var openedWindows: [NSWindow] = []
    private var retainedMaterialWindows: [FeedbackMaterialWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r49-host")
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        let hostResourcesURL = Bundle(for: FeedbackMaterialWindow.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("FluxMarkdown.app")
        LocalizationManager.resourceBundleProvider = { Bundle(url: hostResourcesURL) ?? Bundle(for: FeedbackMaterialWindow.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        resetAllTestingHooks()
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        retainedMaterialWindows.removeAll()
        resetAllTestingHooks()
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
        }
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func resetAllTestingHooks() {
        MainActor.assumeIsolated {
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }


    // MARK: - F-01 (P1): Keep Both and Use Restored with a remaining damaged sibling keep the parent recovery gate active


    // MARK: - F-02 (P1): Post-commit payload disappearance rolls back stale index, retains warning, and startup preserves missing-target records


    // MARK: - F-03 (P2): Quick Look reconciliation keeps ledger intact and returns unresolved if terminal committed readback fails

    func testF03_QuickLookReconciliationPreservesLedgerWhenCommittedStateReadbackFails() throws {
        let ledgerURL = isolation.rootDirectory.appendingPathComponent("f03-ql-ledger.json")
        let activeLedger: [String: Any] = [
            "schemaVersion": 2,
            "transactionID": "tx-f03-readback-fail",
            "transactionState": "active",
            "editorsRestored": true,
            "hasPreDisplayOrder": false,
            "hasPreUserHasOrdered": false,
            "wroteDisplayOrder": false,
            "displayOrderIntent": false,
            "wroteUserHasOrdered": false,
            "userHasOrderedIntent": false,
            "wrotePluginElection": false,
            "pluginElectionRollbackState": "not-needed"
        ]
        try JSONSerialization.data(withJSONObject: activeLedger).write(to: ledgerURL)

        var removeCalled = false
        let outcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            removeLedgerProvider: { _ in
                removeCalled = true
                try FileManager.default.removeItem(at: ledgerURL)
            },
            transactionIDReaderForTesting: { _ in "tx-f03-readback-fail" },
            transactionStateReaderForTesting: { _ in nil }
        )

        XCTAssertEqual(outcome, QuickLookRegistration.StartupReconciliationOutcome.unresolved, "F-03: Failed/timed-out committed state readback must return .unresolved")
        XCTAssertFalse(removeCalled, "F-03: Present ledger must NOT be unlinked without verified terminal committed state")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledgerURL.path), "F-03: Ledger must stay on disk for next recovery pass")

        // When committed state readback succeeds, reconciliation removes the ledger and returns .reconciled.
        var removeSucceeded = false
        let recoveredOutcome = QuickLookRegistration.reconcileInterruptedGUILedgerDetailed(
            at: ledgerURL,
            orderSnapshotProvider: { QuickLookRegistration.OrderPreferencesSnapshot(displayOrder: .absent, userHasOrdered: .absent) },
            removeLedgerProvider: { url in
                removeSucceeded = true
                try FileManager.default.removeItem(at: url)
            }
        )
        XCTAssertEqual(recoveredOutcome, QuickLookRegistration.StartupReconciliationOutcome.reconciled)
        XCTAssertTrue(removeSucceeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURL.path))
    }
}
