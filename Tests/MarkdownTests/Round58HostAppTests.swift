import AppKit
import Foundation
import XCTest

final class Round58HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r58-host")
        LaunchDocumentRestoration.resetCacheForTesting()
        LaunchRestorationApplication.didDeclineRestoreWindowDuringLaunch = false
    }

    override func tearDown() {
        LaunchDocumentRestoration.enabledReaderForTesting = nil
        LaunchDocumentRestoration.resetCacheForTesting()
        LaunchRestorationApplication.didDeclineRestoreWindowDuringLaunch = false
        AppDelegate.terminationNeedsLocalStateFlushOverrideForTesting = nil
        AppDelegate.terminationLocalStateFlusherForTesting = nil
        AppDelegate.terminationNeedsFlushOverrideForTesting = nil
        AppDelegate.terminationFailureDeciderFullForTesting = nil
        AppDelegate.terminationWarningAlertPresenterForTesting = nil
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

    // MARK: - H58-01 (P1): Reply-tracking preference stays off-main on launch, refresh, toggle, and error UI


    // MARK: - H58-02 (P2): Star reminder writes are tracked as pending persistence and included in quit drain

    @MainActor
    func testH58_02_StarReminderPendingWriteIsTrackedAndDrainedOnTermination() throws {
        let suiteName = "Round58.H02.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = StarReminderStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: { nil }
        )
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isInitialLoadPendingForTesting && !store.hasPendingPersistence })

        let writeGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<4 { writeGate.signal() } }
        let writeLock = NSLock()
        var writerOnMain: Bool?
        var persistedState: StarReminderState?
        store.writerForTesting = { data in
            writeLock.lock()
            writerOnMain = Thread.isMainThread
            writeLock.unlock()
            _ = writeGate.wait(timeout: .now() + 2.0)
            let decoded = try? JSONDecoder().decode(StarReminderState.self, from: data)
            writeLock.lock()
            persistedState = decoded
            writeLock.unlock()
        }

        store.stop(.optedOut)
        XCTAssertTrue(store.hasPendingPersistence, "Queued Star reminder opt-out write must be tracked as pending")

        // Bounded drain times out cleanly while write is blocked, then succeeds once write finishes!
        var timedOutResult: Bool?
        store.waitForPendingPersistenceAsync(timeout: 0.05) { ok in timedOutResult = ok }
        XCTAssertTrue(waitUntil(timeout: 1.0) { timedOutResult == false })

        var drainedOK: Bool?
        store.waitForPendingPersistenceAsync(timeout: 2.0) { ok in drainedOK = ok }
        writeGate.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { drainedOK == true })
        XCTAssertFalse(store.hasPendingPersistence)
        writeLock.lock()
        XCTAssertEqual(writerOnMain, false)
        XCTAssertEqual(persistedState?.stopReason, .optedOut)
        writeLock.unlock()

        // Verify AppDelegate.applicationShouldTerminate defers quit when local-state flush is pending!
        let app = NSApplication.shared
        AppDelegate.terminationNeedsFlushOverrideForTesting = (prefs: false, followUp: false, telemetry: false)
        AppDelegate.terminationNeedsLocalStateFlushOverrideForTesting = true
        var flusherInvoked = false
        var finishFlush: ((Bool) -> Void)?
        AppDelegate.terminationLocalStateFlusherForTesting = { _, cb in
            flusherInvoked = true
            finishFlush = cb
        }
        var deciderCalled = false
        AppDelegate.terminationFailureDeciderFullForTesting = { prefRes, _, _ in
            XCTAssertFalse(prefRes.preferencesSaved, "Local-state flush failure must surface in preferencesSaved")
            deciderCalled = true
            return false
        }
        let reply = AppDelegate().applicationShouldTerminate(app)
        XCTAssertEqual(reply, .terminateLater, "Pending Star reminder/local state write must defer termination")
        XCTAssertTrue(flusherInvoked)
        finishFlush?(false)
        XCTAssertTrue(waitUntil(timeout: 2.0) { deciderCalled }, "Termination failure decider must run before teardown")
    }

    // MARK: - H58-03 (P2): Timed-out restoration preference still presents fallback Welcome window

    @MainActor
    func testH58_03_TimedOutRestorationReadDeclinesResumeAndStillPresentsFallbackWelcome() throws {
        let suiteName = "Round58.H03.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: LaunchDocumentRestoration.preferenceKey)

        // Simulate cfprefsd stall exceeding the bounded read timeout.
        let stallGate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { stallGate.signal() } }
        LaunchDocumentRestoration.enabledReaderForTesting = { _ in
            _ = stallGate.wait(timeout: .now() + 2.0)
            return false
        }

        // 1. AppKit Resume gate declines restoration on timeout and records the decline.
        var superRestoreCalled = false
        var completionCalled = false
        let gateReturned = LaunchRestorationApplication.evaluateRestoreWindowGate(
            store: defaults,
            timeout: 0.05,
            performSuperRestore: {
                superRestoreCalled = true
                return true
            },
            completionHandler: { window, error in
                XCTAssertNil(window)
                XCTAssertNil(error)
                completionCalled = true
            }
        )
        XCTAssertTrue(gateReturned)
        XCTAssertTrue(waitUntil(timeout: 1.0) { completionCalled })
        XCTAssertFalse(superRestoreCalled)
        XCTAssertTrue(LaunchRestorationApplication.didDeclineRestoreWindowDuringLaunch)

        // 2. Host Welcome fallback MUST still schedule and invoke presentWelcome on timeout
        //    (no mismatch from an omitted `true` fallback suppressing Welcome!).
        var welcomePresented = false
        AppDelegate.evaluateWelcomeFallbackAfterLaunch(
            store: defaults,
            timeout: 0.05,
            delay: 0.02,
            hasOpenDocuments: { false },
            hasVisibleMainWindow: { false },
            presentWelcome: { welcomePresented = true }
        )
        XCTAssertTrue(waitUntil(timeout: 1.5) { welcomePresented }, "Welcome fallback must run when restoration read times out")

        // 3. When restoration IS explicitly enabled and NOT declined, Welcome fallback stays suppressed.
        for _ in 0..<8 { stallGate.signal() }
        // Let any prior stalled reads drain off the serial LaunchDocumentRestoration queue before Part 3.
        let drainExp = expectation(description: "drain restoration queue")
        LaunchDocumentRestoration.enabledReaderForTesting = { _ in true }
        LaunchDocumentRestoration.readEnabledAsync(in: defaults, timeout: 2.0) { _ in drainExp.fulfill() }
        wait(for: [drainExp], timeout: 2.0)
        LaunchDocumentRestoration.resetCacheForTesting()
        LaunchRestorationApplication.didDeclineRestoreWindowDuringLaunch = false
        var unexpectedWelcome = false
        AppDelegate.evaluateWelcomeFallbackAfterLaunch(
            store: defaults,
            timeout: 0.05,
            delay: 0.02,
            hasOpenDocuments: { false },
            hasVisibleMainWindow: { false },
            presentWelcome: { unexpectedWelcome = true }
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(unexpectedWelcome, "Welcome fallback must not fire when document restoration is enabled")
    }
}
