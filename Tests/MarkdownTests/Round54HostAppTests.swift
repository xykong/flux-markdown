import AppKit
import Foundation
import XCTest

final class Round54HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var openedWindows: [NSWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r54-host")
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        AppDelegate.presentOpenFailureForTesting = nil
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        AppDelegate.presentOpenFailureForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 3.0, _ predicate: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - F-01 (P2): In-flight requested-path sequence high-water cannot be evicted by 256+ other paths

    @MainActor
    func testF01_RequestedPathHighWaterSurvivesMoreThan256DistinctRequestsWhileInFlight() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let delegate = AppDelegate()
        let posStore = DocumentPositionStore()
        let searchStore = DocumentPositionStore()
        let placementStore = DocumentWindowPlacementStore()

        // Fail-closed invariant: an unrecorded/missing requested path must NEVER be treated as current!
        XCTAssertFalse(
            AppDelegate.isRequestedURLArrivalCurrent(1, for: "/never-recorded/path.md"),
            "F-01: Missing requested-path entry must not be treated as current"
        )

        let pathA = rootDir.appendingPathComponent("alias-a.md")
        let targetOld = rootDir.appendingPathComponent("target-old.md")
        let targetNew = rootDir.appendingPathComponent("target-new.md")

        var pendingOldResolve: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var pendingNewResolve: ((Result<(url: URL, canonicalPath: String), Error>) -> Void)?
        var openedURLs: [URL] = []
        var oldSupersededCount = 0
        var newSupersededCount = 0
        var presentedFailureCount = 0

        AppDelegate.presentOpenFailureForTesting = { _, _ in
            presentedFailureCount += 1
        }

        let reqA1 = try XCTUnwrap(DocumentOpenRequest(url: try XCTUnwrap(DocumentOpenRequest.searchURL(for: pathA))))
        let reqA2 = try XCTUnwrap(DocumentOpenRequest(url: try XCTUnwrap(DocumentOpenRequest.searchURL(for: pathA))))
        // Submit older request A1 and newer request A2 for the same requested path, keeping BOTH pending.
        delegate.handleDocumentOpenRequest(
            reqA1,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { _, cb in pendingOldResolve = cb },
            openDocument: { url, cb in
                openedURLs.append(url)
                cb(nil, false, nil)
            },
            onSuperseded: { oldSupersededCount += 1 }
        )
        delegate.handleDocumentOpenRequest(
            reqA2,
            positionStore: posStore,
            searchStore: searchStore,
            placementStore: placementStore,
            resolveCanonical: { _, cb in pendingNewResolve = cb },
            openDocument: { url, cb in
                openedURLs.append(url)
                cb(nil, false, nil)
            },
            onSuperseded: { newSupersededCount += 1 }
        )

        XCTAssertEqual(AppDelegate.inFlightRequestedPathCountForTesting(for: pathA.standardizedFileURL.path), 2)

        // Flood with 280 distinct other path requests (exceeding the 256-entry idle cap) and settle them all.
        var otherOpenedCount = 0
        for i in 0..<280 {
            let otherURL = rootDir.appendingPathComponent("other-\(i).md")
            let otherReq = try XCTUnwrap(DocumentOpenRequest(url: try XCTUnwrap(DocumentOpenRequest.searchURL(for: otherURL))))
            delegate.handleDocumentOpenRequest(
                otherReq,
                positionStore: posStore,
                searchStore: searchStore,
                placementStore: placementStore,
                resolveCanonical: { url, cb in
                    cb(.success((url: url, canonicalPath: url.standardizedFileURL.path)))
                },
                openDocument: { _, cb in
                    otherOpenedCount += 1
                    cb(nil, false, nil)
                }
            )
        }
        XCTAssertTrue(waitUntil(timeout: 3.0) {
            otherOpenedCount == 280 && AppDelegate.requestedPathSequenceCountForTesting() <= 257
        }, "F-01: All 280 distinct requests should settle and idle map stay bounded while pinning in-flight pathA")
        XCTAssertEqual(AppDelegate.inFlightRequestedPathCountForTesting(for: pathA.standardizedFileURL.path), 2)

        // Deliver the OLDER A1 resolution late -> MUST be rejected as superseded despite 280 intervening paths!
        try XCTUnwrap(pendingOldResolve)(.success((url: targetOld, canonicalPath: targetOld.standardizedFileURL.path)))
        XCTAssertEqual(oldSupersededCount, 1, "F-01: Older in-flight request must be rejected as superseded")
        XCTAssertTrue(openedURLs.isEmpty, "F-01: Superseded older request must not open old target")
        XCTAssertEqual(AppDelegate.inFlightRequestedPathCountForTesting(for: pathA.standardizedFileURL.path), 1)

        // Deliver the NEWER A2 resolution -> MUST be admitted!
        try XCTUnwrap(pendingNewResolve)(.success((url: targetNew, canonicalPath: targetNew.standardizedFileURL.path)))
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            openedURLs.count == 1 && AppDelegate.inFlightRequestedPathCountForTesting(for: pathA.standardizedFileURL.path) == 0
        }, "F-01: Newer request must open targetNew and release its in-flight lease cleanly")
        XCTAssertEqual(openedURLs.first?.standardizedFileURL, targetNew.standardizedFileURL)
        XCTAssertEqual(newSupersededCount, 0)
        XCTAssertEqual(presentedFailureCount, 0)
        XCTAssertLessThanOrEqual(AppDelegate.requestedPathSequenceCountForTesting(), 256,
                                 "F-01: Once idle, total entries must evict back within the 256-entry cap")
    }

    // MARK: - F-02 (P2): Post-release ZIP verification obeys monotonic deadline and settles ticket once


}
