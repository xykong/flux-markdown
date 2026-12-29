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
        FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = nil
        FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = nil
    }

    override func tearDown() {
        for win in openedWindows {
            win.isReleasedWhenClosed = false
            win.close()
        }
        openedWindows.removeAll()
        AppDelegate.presentOpenFailureForTesting = nil
        AppDelegate.resetRequestedURLOpenSequencesForTesting()
        FeedbackMaterialWindow.detachedZIPRetryDestinationProviderForTesting = nil
        FeedbackMaterialWindow.detachedZIPRetryCompletionForTesting = nil
        FeedbackMaterialWindow.resetRetainedAndPreservedForTesting()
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

    @MainActor
    func testF02_PostReleaseZIPVerificationTimeoutSettlesTicketOnceAndClearsBusyStateInLiveWindow() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed, scope: UUID(), environment: [:], settings: [:])
        let draft = IncidentDraft(incident)
        let win = FeedbackMaterialWindow(draft)
        if let nsWin = win.window {
            nsWin.isReleasedWhenClosed = false
            openedWindows.append(nsWin)
        }

        let pkg = try FeedbackReproduction.prepare(
            source: "# Stalled verification test\n",
            mode: "sample",
            diagnostics: "safe diagnostics",
            incident: incident.id,
            originalURL: nil,
            resources: []
        )
        let dest = rootDir.appendingPathComponent("f02-live-timeout.zip")

        let readGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { readGate.signal() } }
        let readLock = NSLock()
        var readCalls = 0
        var sawCancelSignal = false

        // Pre-release check runs cleanly (call 1), post-release check stalls indefinitely (call 2).
        win.zipPostPublishVerifyTimeoutForTesting = 0.08
        win.zipPostPublishVerifyReaderForTesting = { url, shouldCancel in
            readLock.lock()
            readCalls += 1
            let callNum = readCalls
            readLock.unlock()
            if callNum >= 2 {
                _ = readGate.wait(timeout: .now() + 5.0)
                if shouldCancel() {
                    readLock.lock(); sawCancelSignal = true; readLock.unlock()
                }
            }
            return try Data(contentsOf: url)
        }

        var completionCount = 0
        var lastResult: Result<URL, Error>?
        win.writePackageAsync(to: dest, package: pkg) { result in
            completionCount += 1
            lastResult = result
        }

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            completionCount == 1 && !DestinationPublicationQueue.shared.hasPendingConfirmedWrites
        }, "F-02: Stalled post-release ZIP verification must time out within deadline and release quit drain ticket")

        if case .failure(let err) = lastResult {
            let nsErr = err as NSError
            XCTAssertEqual(nsErr.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(nsErr.code, Int(ETIMEDOUT))
        } else {
            XCTFail("F-02: Expected ETIMEDOUT failure, got \(String(describing: lastResult))")
        }
        XCTAssertNil(win.packageURL, "F-02: Unverified ZIP must not be exposed as packageURL")
        XCTAssertNotEqual(win.statusTextForTesting, ErrorFeedback.text("Preparing ZIP…"),
                          "F-02: Busy status must clear after verification timeout")

        // Unblock the stalled reader late and verify single-settlement guarantee (no duplicate callbacks!).
        readGate.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            readLock.lock(); defer { readLock.unlock() }
            return sawCancelSignal
        }, "F-02: Watchdog must signal cooperative cancellation to blocked verification reader")
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.08))
        XCTAssertEqual(completionCount, 1, "F-02: Late worker exit must never double-settle completion or ticket")
        XCTAssertNil(win.packageURL)
        XCTAssertFalse(DestinationPublicationQueue.shared.hasPendingConfirmedWrites)
    }

    @MainActor
    func testF02_PostReleaseZIPVerificationTimeoutAfterCloseSurfacesDetachedRecoveryOnce() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let incident = ErrorIncident(kind: .renderer, source: .app, phase: .failed, scope: UUID(), environment: [:], settings: [:])
        let draft = IncidentDraft(incident)
        let win = FeedbackMaterialWindow(draft)
        if let nsWin = win.window {
            nsWin.isReleasedWhenClosed = false
            openedWindows.append(nsWin)
        }

        let pkg = try FeedbackReproduction.prepare(
            source: "# Detached stalled verification test\n",
            mode: "sample",
            diagnostics: "safe diagnostics",
            incident: incident.id,
            originalURL: nil,
            resources: []
        )
        let dest = rootDir.appendingPathComponent("f02-detached-timeout.zip")
        let enteredLock = NSLock()
        var enteredVerify = false
        let stallGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { stallGate.signal() } }

        win.zipPostPublishVerifyTimeoutForTesting = 0.12
        win.beforeZIPPostReleaseVerifyHookForTesting = { _ in
            enteredLock.lock()
            enteredVerify = true
            enteredLock.unlock()
            _ = stallGate.wait(timeout: .now() + 5.0)
        }

        var detachedCalls = 0
        var detachedStage: String?
        var detachedErrorCode: Int?
        win.detachedZIPSaveFailurePresenterForTesting = { inc, _, err, _ in
            detachedCalls += 1
            detachedStage = inc.stage
            detachedErrorCode = (err as NSError).code
        }

        var completionCalls = 0
        win.writePackageAsync(to: dest, package: pkg) { _ in
            completionCalls += 1
        }

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            enteredLock.lock(); defer { enteredLock.unlock() }
            return enteredVerify
        }, "F-02: Must enter post-release verification hook")
        win.window?.close()
        XCTAssertTrue(win.isClosedForTesting)

        XCTAssertTrue(waitUntil(timeout: 3.0) {
            detachedCalls == 1 && completionCalls == 1 && !DestinationPublicationQueue.shared.hasPendingConfirmedWrites
        }, "F-02: Detached stalled post-release verification must time out, surface recovery, and settle ticket once")
        XCTAssertEqual(detachedStage, "material-zip-verify")
        XCTAssertEqual(detachedErrorCode, Int(ETIMEDOUT))

        // Unblock stalled hook late -> must NOT double-present or double-settle!
        stallGate.signal()
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.08))
        XCTAssertEqual(detachedCalls, 1)
        XCTAssertEqual(completionCalls, 1)
        XCTAssertFalse(DestinationPublicationQueue.shared.hasPendingConfirmedWrites)
    }
}
