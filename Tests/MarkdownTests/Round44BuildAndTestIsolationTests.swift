import Foundation
import WebKit
import XCTest

/// Isolated XCTest regressions for Round 44 build/test isolation findings (F-04 and F-29).
final class Round44BuildAndTestIsolationTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("r44-iso-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - F-04 (P0): Inherited FLUX_QL_CHANGE_LEDGER sentinel survives Quick Look repair tests untouched

    func testF04_InheritedQuickLookLedgerSentinelRemainsByteIdenticalWithNoAdjacentLocks() throws {
        let outerDir = try makeTempDir("f04-sentinel")
        let sentinelLedger = outerDir.appendingPathComponent("real-user-ledger.json")
        let sentinelBytes = Data("{\"sentinel\":\"real-user-recovery-record\",\"version\":1}\n".utf8)
        try sentinelBytes.write(to: sentinelLedger)

        let priorEnv = getenv("FLUX_QL_CHANGE_LEDGER").map { String(cString: $0) }
        setenv("FLUX_QL_CHANGE_LEDGER", sentinelLedger.path, 1)
        defer {
            if let priorEnv {
                setenv("FLUX_QL_CHANGE_LEDGER", priorEnv, 1)
            } else {
                unsetenv("FLUX_QL_CHANGE_LEDGER")
            }
        }

        // Installing TestEnvironmentIsolationGuard (as Round6HostAppTests now does) must strip
        // inherited FLUX_QL_CHANGE_LEDGER and route repairs into the disposable fixture directory.
        let guardIso = try TestEnvironmentIsolationGuard(label: "r44-f04")
        defer { guardIso.tearDown() }

        XCTAssertNil(getenv("FLUX_QL_CHANGE_LEDGER"), "F-04: Isolation guard must strip inherited FLUX_QL_CHANGE_LEDGER")

        let fakeApp = guardIso.rootDirectory.appendingPathComponent("FluxMarkdown.app", isDirectory: true)
        let fakeExt = fakeApp.appendingPathComponent("Contents/PlugIns/MarkdownPreview.appex", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeExt, withIntermediateDirectories: true)

        var liveOrder = ["com.example.A"]
        var liveFlag = false
        let isolatedLedgerSuccess = guardIso.rootDirectory.appendingPathComponent("isolated-success-ledger.json")
        let okRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: [:],
            orderSnapshotProvider: { .init(displayOrder: .valid(liveOrder), userHasOrdered: .valid(liveFlag)) },
            runner: { exec, args in
                if exec == "/usr/bin/pluginkit" && args.first == "-m" {
                    return RegistrationCommandResult(status: 0, output: "+    \(QuickLookRegistration.identifier)(1.0)\t\(fakeExt.path)\n")
                }
                if exec == "/usr/bin/defaults" && args.count >= 4 && args[0] == "write" && args[2] == "displayOrder" {
                    liveOrder = Array(args.dropFirst(4))
                } else if exec == "/usr/bin/defaults" && args.count >= 5 && args[0] == "write" && args[2] == "userHasOrdered" {
                    liveFlag = (args[4] == "true")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] },
            ledgerURL: isolatedLedgerSuccess
        )
        XCTAssertTrue(okRes.succeeded, "F-04: Expected mocked repair to succeed: \(okRes.errors)")

        let isolatedLedgerFailure = guardIso.rootDirectory.appendingPathComponent("isolated-failure-ledger.json")
        let failRes = QuickLookRegistration.repair(
            appURL: fakeApp,
            explicitEditors: [:],
            orderSnapshotProvider: { .init(displayOrder: .valid(["com.example.A"]), userHasOrdered: .valid(false)) },
            runner: { exec, _ in
                if exec == "/usr/bin/codesign" {
                    return RegistrationCommandResult(status: 1, output: "simulated codesign failure")
                }
                return RegistrationCommandResult(status: 0, output: "")
            },
            restore: { _ in [] },
            ledgerURL: isolatedLedgerFailure
        )
        XCTAssertFalse(failRes.succeeded)

        // Sentinel outside the fixture must remain byte-for-byte identical with zero adjacent lock files.
        XCTAssertEqual(try Data(contentsOf: sentinelLedger), sentinelBytes,
                       "F-04: External FLUX_QL_CHANGE_LEDGER sentinel must never be overwritten")
        let outerItems = try FileManager.default.contentsOfDirectory(atPath: outerDir.path)
        XCTAssertEqual(outerItems, ["real-user-ledger.json"],
                       "F-04: No adjacent lock or scratch files may be created beside inherited ledger sentinel")
    }

    // MARK: - F-29 (P2): ReadingJourneyStore isolation leaves standard defaults and prior store untouched

    @MainActor
    func testF29_IsolatedReadingJourneyStoreLeavesStandardDefaultsAndOuterStoreUntouchedAcrossOrders() throws {
        // Preseed a dedicated outer store (simulating process-wide state before isolated tests run)
        // and snapshot BOTH standard-defaults keys (`readingSnapshots.v1` and `ReadingJourneyRecordsV1`).
        let outerSuiteName = "flux.test.r44.f29.outer.\(UUID().uuidString)"
        let outerDefaults = try XCTUnwrap(UserDefaults(suiteName: outerSuiteName))
        defer { UserDefaults().removePersistentDomain(forName: outerSuiteName) }

        let outerDir = try makeTempDir("f29-outer")
        let outerDoc = outerDir.appendingPathComponent("outer.md")
        try "# Outer".write(to: outerDoc, atomically: true, encoding: .utf8)
        let outerCanon = ReadingJourneyStore.path(outerDoc)
        let outerStore = ReadingJourneyStore(defaults: outerDefaults)
        let outerSnap = ReadingSnapshot(id: "outer-sec", hash: "abc", index: 2, top: 10, scrollY: 420, zoom: 1.1)
        outerStore.save(outerSnap, for: outerDoc, canonicalPath: outerCanon)
        outerStore.jump(in: outerDoc, from: .initial, to: outerSnap, canonicalPath: outerCanon)

        let savedOuterOverride = ReadingJourneyStore.sharedOverrideForTesting
        ReadingJourneyStore.sharedOverrideForTesting = outerStore
        defer { ReadingJourneyStore.sharedOverrideForTesting = savedOuterOverride }

        let stdV1Before = UserDefaults.standard.data(forKey: "readingSnapshots.v1")
        let stdLegacyBefore = UserDefaults.standard.data(forKey: "ReadingJourneyRecordsV1")
        let outerDataBefore = outerDefaults.data(forKey: "readingSnapshots.v1")
        let outerHistoryCountBefore = outerStore.history.count
        let outerCursorBefore = outerStore.cursor

        func runCaseA() throws {
            let iso = try TestEnvironmentIsolationGuard(label: "r44-f29-a")
            defer { iso.tearDown() }
            XCTAssertTrue(ReadingJourneyStore.shared === iso.readingJourneyStore)
            let docA = iso.rootDirectory.appendingPathComponent("docA.md")
            try "# A".write(to: docA, atomically: true, encoding: .utf8)
            let canonA = ReadingJourneyStore.path(docA)
            let snapA = ReadingSnapshot(id: "secA", hash: "", index: 1, top: 0, scrollY: 222, zoom: 1.25)
            ReadingJourneyStore.shared.save(snapA, for: docA, canonicalPath: canonA)
            ReadingJourneyBridge.handleBody(
                [
                    "action": "save",
                    "generation": "genA",
                    "documentId": ReadingJourneyStore.documentID(canonicalPath: canonA),
                    "state": ReadingSnapshot(id: "secA2", hash: "", index: 2, top: 5, scrollY: 333, zoom: 1.5).object,
                ],
                webView: nil,
                url: docA,
                canonicalPath: canonA,
                generation: "genA",
                allowNavigation: true,
                allowSave: true
            )
            XCTAssertEqual(ReadingJourneyStore.shared.state(canonicalPath: canonA)?.scrollY, 333)
            XCTAssertNil(ReadingJourneyStore.shared.state(canonicalPath: outerCanon),
                         "F-29: Isolated store must not inherit outer preseeded records")
        }

        func runCaseB() throws {
            let iso = try TestEnvironmentIsolationGuard(label: "r44-f29-b")
            defer { iso.tearDown() }
            XCTAssertTrue(ReadingJourneyStore.shared === iso.readingJourneyStore)
            let docB1 = iso.rootDirectory.appendingPathComponent("docB1.md")
            let docB2 = iso.rootDirectory.appendingPathComponent("docB2.md")
            try "# B1".write(to: docB1, atomically: true, encoding: .utf8)
            try "# B2".write(to: docB2, atomically: true, encoding: .utf8)
            ReadingJourneyStore.shared.followedLink(
                from: docB1,
                state: .initial,
                to: docB2,
                originCanonicalPath: ReadingJourneyStore.path(docB1),
                targetCanonicalPath: ReadingJourneyStore.path(docB2)
            )
            XCTAssertTrue(ReadingJourneyStore.shared.canBack)
            XCTAssertEqual(ReadingJourneyStore.shared.history.count, 2)
        }

        // Run both cases in both orders (A then B, B then A).
        try runCaseA()
        try runCaseB()
        try runCaseB()
        try runCaseA()

        XCTAssertTrue(ReadingJourneyStore.shared === outerStore, "F-29: Outer store override must be restored cleanly")
        XCTAssertEqual(UserDefaults.standard.data(forKey: "readingSnapshots.v1"), stdV1Before,
                       "F-29: UserDefaults.standard readingSnapshots.v1 must remain unchanged")
        XCTAssertEqual(UserDefaults.standard.data(forKey: "ReadingJourneyRecordsV1"), stdLegacyBefore,
                       "F-29: UserDefaults.standard ReadingJourneyRecordsV1 must remain unchanged")
        XCTAssertEqual(outerDefaults.data(forKey: "readingSnapshots.v1"), outerDataBefore,
                       "F-29: Outer store defaults payload must remain unchanged")
        XCTAssertEqual(outerStore.history.count, outerHistoryCountBefore,
                       "F-29: Outer store history count must remain unchanged")
        XCTAssertEqual(outerStore.cursor, outerCursorBefore,
                       "F-29: Outer store cursor must remain unchanged")
        XCTAssertEqual(outerStore.state(canonicalPath: outerCanon), outerSnap,
                       "F-29: Outer store snapshot must remain unchanged")
    }
}
