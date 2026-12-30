import AppKit
import Darwin
import Foundation
import XCTest

private final class Round30HostMockProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let h: ((URLRequest) -> (Int, [String: String], Data))?
        Self.lock.lock()
        h = Self.handler
        Self.lock.unlock()
        guard let h, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, headers, data) = h(request)
        if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Isolated regression tests for Round 30 Wave R30-3 (Host App & CLI: H-01..H-14).
final class Round30HostAppTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!
    private var isolatedSuites: [String] = []
    private var openedWindows: [IncidentReportWindow] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r30-host")
        Round30HostMockProtocol.lock.lock()
        Round30HostMockProtocol.handler = nil
        Round30HostMockProtocol.lock.unlock()
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        LocalizationManager.resetForTesting(defaults: isolation.defaults)
        LocalizationManager.resourceBundleProvider = { Bundle(for: Round30HostAppTests.self) }
        LocalizationManager.bootstrapInProcess(initialPreference: "en")
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
    }

    override func tearDown() {
        for win in openedWindows {
            win.close()
        }
        openedWindows.removeAll()
        MainActor.assumeIsolated {
            Self.resetMainActorHooks()
        }
        Round30HostMockProtocol.lock.lock()
        Round30HostMockProtocol.handler = nil
        Round30HostMockProtocol.lock.unlock()
        ErrorFeedback.supplementProvider = nil
        ErrorFeedback.showFollowUp = nil
        ErrorFeedback.materialPresenter = nil
        DestinationPublicationQueue.shared.replaceExistingConfirmationProviderForTesting = nil
        if let defaults = isolation?.defaults {
            LocalizationManager.resetForTesting(defaults: defaults)
            LocalizationManager.apply(languageCode: "en")
        }
        for suite in isolatedSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    @MainActor
    private static func resetMainActorHooks() {
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }

    @MainActor
    private func waitUntilAsync(timeout: TimeInterval = 5.0, _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "flux.test.r30.host.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func makeMockClient() -> FeedbackAttachmentClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Round30HostMockProtocol.self]
        return FeedbackAttachmentClient(configuration: cfg)
    }

    // MARK: - H-01 (P1): Quit-spilled general draft without attachment/failed-save is reconciled on relaunch, restorable, and discardable (reclaiming quota)


    // MARK: - H-02 (P1): Frozen-snapshot confirmation exports ONLY stored bytes (for both Copy and Save)


    // MARK: - H-03 (P2): Manual copy fallback refreshes immediately when public attachment is excluded or sharing unchecked


    // MARK: - H-04 (P2): Report window `.notFound` on Delete reports unconfirmed remote status (never "Local attachment draft discarded")


    // MARK: - H-05 (P2): Intact saved reproduction.zip remains reviewable & reusable when document.txt sidecar is missing


    // MARK: - H-06 (P2): General feedback Save Snapshot replaces an existing destination after clipboard failure


    // MARK: - H-07 (P2): Locked direct-registration marker retains Stop Tracking suppression across refreshes until removed


    // MARK: - H-08 (P2): Review Last Error (`showLatest`) runs bounded supplement collection BEFORE display


    // MARK: - H-09 (P2): Delayed browser launch failure routes to live replacement window after original closed


    // MARK: - H-10 (P2): Closing deferred search window discards by ID without blocking symlink resolution on main thread

    @MainActor
    func testH30_10_ClosingDeferredSearchWindowDiscardsByIDWithoutBlockingSymlinkResolution() throws {
        let store = DocumentWindowPlacementStore()
        var blockingResolveCalled = false
        store.onBlockingSymlinkResolveForTesting = { _ in blockingResolveCalled = true }

        let dir = isolation.rootDirectory.appendingPathComponent("h10-win-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        try "# A\n".write(to: fileA, atomically: true, encoding: .utf8)
        try "# B\n".write(to: fileB, atomically: true, encoding: .utf8)

        let placement = try XCTUnwrap(SearchWindowPlacement(
            frame: CGRect(x: 100, y: 100, width: 600, height: 500),
            displayID: 1
        ))
        // Queue placement for A and B (B stays pending throughout).
        _ = store.set(placement, for: fileA, canonicalPath: fileA.standardizedFileURL.path)
        _ = store.set(placement, for: fileB, canonicalPath: fileB.standardizedFileURL.path)

        let winA = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        winA.isReleasedWhenClosed = false
        // Attach deferred placement to winA (simulating multi-tab/full-screen window with nil canonicalPath).
        _ = WindowAccessor.applyPendingSearchPlacement(
            to: winA,
            for: fileA,
            canonicalPath: nil,
            store: store,
            allowBlockingSymlinkResolution: false,
            fullScreenContextProvider: { _ in true }
        )

        // Newer open for A without placement removes A's entry & mapping while B stays pending!
        _ = store.recordArrivalIfNewer(for: fileA, canonicalPath: fileA.standardizedFileURL.path, arrivalSequence: store.currentSequence + 1)
        XCTAssertTrue(store.hasPendingPlacements, "Precondition: B remains pending")

        blockingResolveCalled = false
        WindowAccessor.clearDeferredSearchPlacement(for: winA)
        XCTAssertFalse(blockingResolveCalled,
                       "H-10: Closing a deferred search window must NOT perform synchronous symlink resolution on the main thread")
        XCTAssertNotNil(store.peekID(for: fileB, canonicalPath: fileB.standardizedFileURL.path, allowBlockingResolve: false),
                        "H-10: Clearing A's deferred placement must leave B's pending placement intact")
    }

    // MARK: - H-11 (P2): First-time local staging failure (ENOSPC) gives storage guidance instead of blaming nonexistent upload


    // MARK: - H-12 (P2): Report save, archive save, restored rows, and spill cleanup use `.fileSave` & allowlisted stages


    // MARK: - H-13 (P3): Quick Look diagnostics classifies invalid schema-2 `committed` (missing txID) and unsupported schema cleanly

    func testH30_13_QuickLookDiagnosticsRejectsSchema2CommittedWithoutTransactionIDAndUnsupportedSchema() throws {
        let dir = isolation.rootDirectory.appendingPathComponent("h13-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Case 1: Schema 2 `committed` WITHOUT `transactionID` -> MUST report "unreadable", NOT "committed"!
        let missingTxURL = dir.appendingPathComponent("v2-missing-tx.json")
        try Data("{\"schemaVersion\":2,\"transactionState\":\"committed\"}".utf8).write(to: missingTxURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: missingTxURL), "unreadable",
                       "H-13: Schema-2 committed ledger missing transactionID must NOT report committed")

        // Case 2: Unsupported schemaVersion 99 with `active` -> MUST report "unsupported", NOT "active"!
        let futureURL = dir.appendingPathComponent("v99-active.json")
        try Data("{\"schemaVersion\":99,\"transactionState\":\"active\",\"transactionID\":\"tx-99\"}".utf8).write(to: futureURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: futureURL), "unsupported",
                       "H-13: Unsupported schema version must NOT report active")

        // Case 3: Valid schema-2 committed WITH transactionID -> reports "committed".
        let validV2URL = dir.appendingPathComponent("v2-valid-committed.json")
        try Data("{\"schemaVersion\":2,\"transactionState\":\"committed\",\"transactionID\":\"tx-valid\"}".utf8).write(to: validV2URL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: validV2URL), "committed")

        // Case 4: Valid legacy schema-1 committed without transactionID -> still reports "committed".
        let legacyURL = dir.appendingPathComponent("v1-committed.json")
        try Data("{\"schemaVersion\":1,\"transactionState\":\"committed\"}".utf8).write(to: legacyURL)
        XCTAssertEqual(QuickLookRegistration.readOnlyPendingLedgerStatus(at: legacyURL), "committed")
    }

    // MARK: - H-14 (P3): Quick Look self-test `setup-failed` preserved across capture, validation, and supplement sanitizer

    func testH30_14_SetupFailedProbeOutcomePreservedAcrossPersistenceCaptureValidationAndSanitization() throws {
        let localDefaults = makeIsolatedDefaults()
        let prevProvider = ErrorFeedback.probeDefaultsProvider
        ErrorFeedback.probeDefaultsProvider = { localDefaults }
        defer { ErrorFeedback.probeDefaultsProvider = prevProvider }

        // Earlier verified result was "rendered"; latest setup attempt failed with "setup-failed".
        localDefaults.set("rendered", forKey: "quickLookLastVerifiedProbeResult")
        localDefaults.set("setup-failed", forKey: "quickLookLastProbeResult")

        let incident = ErrorFeedback.capture(.quickLook, reason: .resourceUnavailable, stage: "self-test-setup")
        XCTAssertEqual(incident.previewTest, "setup-failed",
                       "H-14: Capture must preserve 'setup-failed' instead of converting it to 'not-run'")
        XCTAssertTrue(incident.isValid, "H-14: ErrorIncident.isValid must accept previewTest == 'setup-failed'")

        let sanitized = IncidentQuickLookCheck.sanitize([
            "lastExplicitPreviewTest": "setup-failed",
            "lastVerifiedPreviewTest": "rendered",
            "actualFinderProvider": "unknown-registration-is-not-runtime-proof",
        ])
        XCTAssertEqual(sanitized["lastExplicitPreviewTest"], "setup-failed",
                       "H-14: Supplement sanitizer must retain 'setup-failed'")
        XCTAssertEqual(sanitized["lastVerifiedPreviewTest"], "rendered",
                       "H-14: Prior verified outcome must remain separate and preserved")

        let check = IncidentQuickLookCheck(date: Date(), fields: sanitized)
        XCTAssertTrue(check.isValid)
        var enriched = incident
        enriched.quickLookCheck = check
        XCTAssertTrue(enriched.isValid)
        let roundTripped = try XCTUnwrap(ErrorIncident.decode(try enriched.encoded()))
        XCTAssertEqual(roundTripped.previewTest, "setup-failed")
        XCTAssertEqual(roundTripped.quickLookCheck?.fields["lastExplicitPreviewTest"], "setup-failed")
        XCTAssertEqual(roundTripped.quickLookCheck?.fields["lastVerifiedPreviewTest"], "rendered")
    }
}
