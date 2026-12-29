import XCTest
import AppKit
import WebKit

final class Round61SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r61-ql-shared")
        ReadingJourneyStore.sharedOverrideForTesting = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        RecentDocumentHistory.moveProbeTimeoutForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.detachedConflictCopyActionObserverForTesting = nil
        IncidentNotice.detachedManualCopyFallbackPresenterForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
    }

    override func tearDownWithError() throws {
        ReadingJourneyStore.sharedOverrideForTesting = nil
        RecentDocumentHistory.mountedMoveClassifierForTesting = nil
        RecentDocumentHistory.moveProbeTimeoutForTesting = nil
        IncidentNotice.preservedConflictObserverForTesting = nil
        IncidentNotice.detachedConflictCopyActionObserverForTesting = nil
        IncidentNotice.detachedManualCopyFallbackPresenterForTesting = nil
        IncidentNotice.revealPreservedFileHandlerForTesting = nil
        LocalizationManager.apply(languageCode: "en")
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        try super.tearDownWithError()
    }

    private func makeIsolatedDefaults(_ suffix: String) throws -> UserDefaults {
        let suite = "Round61.\(suffix).\(UUID().uuidString)"
        guard let d = UserDefaults(suiteName: suite) else {
            throw TestEnvironmentIsolationGuard.IsolationSetupError.defaultsSuiteUnavailable(suite)
        }
        isolatedDefaultSuites.append(suite)
        return d
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 2.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - Q-F01 (P2): Settings refresh automatic restore save cannot overwrite delayed ReadingJourney snapshot

    @MainActor
    func testQ61_01_SettingsRefreshAutomaticRestorePreservesDelayedSavedPositionWhileUserScrollWins() throws {
        let defaults = try makeIsolatedDefaults("q61-01")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("q61-01-doc.md")
        try "# Top\n\nLong body\n".write(to: docURL, atomically: true, encoding: .utf8)
        let docPath = ReadingJourneyStore.path(docURL)
        let savedSnap = ReadingSnapshot(id: "sec-15", hash: "h15", index: 15, top: 20, scrollY: 1640, zoom: 1.4)
        struct SeedEntry: Codable { var path: String; var state: ReadingSnapshot }
        let seeded = try JSONEncoder().encode([SeedEntry(path: docPath, state: savedSnap)])

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }

        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 2.0
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        ReadingJourneyStore.sharedOverrideForTesting = store

        let vc = PreviewViewController()
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.markCommittedVisibleRenderForTesting()
        vc.setDocumentGenerationForTesting(5, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.setCurrentURLForTesting(docURL)

        var restoredSnapshots: [ReadingSnapshot] = []
        vc.readingRestoreAppliedForTesting = { restoredSnapshots.append($0) }

        let docID = ReadingJourneyStore.documentID(canonicalPath: docPath)
        let gen = vc.currentFeedbackScopeForTesting
        // Simulate render-driven viewport preservation after a settings refresh (`showLineNumbers`)
        // sending an automatic top-of-file save while ReadingJourneyStore is still loading.
        let automaticRefreshSave: [String: Any] = [
            "action": "save",
            "generation": gen,
            "documentId": docID,
            "automatic": true,
            "state": ["id": "top", "hash": "t0", "index": 0, "top": 0.0, "scrollY": 0.0, "zoom": 1.0]
        ]
        let firstOutcome = vc.handleReadingJourneyBodyForTesting(automaticRefreshSave, store: store)
        XCTAssertTrue(firstOutcome.accepted)
        XCTAssertFalse(firstOutcome.isUserInteraction)

        let secondOutcome = vc.handleReadingJourneyBodyForTesting(automaticRefreshSave, store: store)
        XCTAssertTrue(secondOutcome.accepted)
        XCTAssertFalse(secondOutcome.isUserInteraction)

        // Release disk hydration -> saved snapshot MUST win and be restored!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isAwaitingInitialDiskHydration && restoredSnapshots.count == 1 })
        XCTAssertEqual(restoredSnapshots.first?.scrollY, 1640)
        XCTAssertEqual(restoredSnapshots.first?.zoom, 1.4)
        XCTAssertEqual(store.state(canonicalPath: docPath)?.scrollY, 1640)

        // Control: real user scroll (non-automatic) MUST win over a pending disk snapshot.
        let defaults2 = try makeIsolatedDefaults("q61-01-ctrl")
        let entered2 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        defer { release2.signal() }
        let store2 = ReadingJourneyStore(
            defaults: defaults2,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                entered2.signal()
                _ = release2.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 2.0
        )
        XCTAssertEqual(entered2.wait(timeout: .now() + 2.0), .success)
        ReadingJourneyStore.sharedOverrideForTesting = store2

        vc.setDocumentGenerationForTesting(6, canonicalPath: docPath, appliedReadingSnapshot: false)
        restoredSnapshots.removeAll()
        let userScrollBody: [String: Any] = [
            "action": "save",
            "generation": vc.currentFeedbackScopeForTesting,
            "documentId": docID,
            "state": ["id": "sec-4", "hash": "h4", "index": 4, "top": 12.0, "scrollY": 420.0, "zoom": 1.1]
        ]
        let userOutcome = vc.handleReadingJourneyBodyForTesting(userScrollBody, store: store2)
        XCTAssertTrue(userOutcome.accepted)
        XCTAssertTrue(userOutcome.isUserInteraction)
        release2.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store2.isAwaitingInitialDiskHydration })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(restoredSnapshots.isEmpty, "Real user scroll must cancel deferred snapshot restore")
        XCTAssertEqual(store2.state(canonicalPath: docPath)?.scrollY, 420)
    }

    // MARK: - Q-F02 (P2): Hydrated global zoom does not disqualify a later document snapshot restore

    @MainActor
    func testQ61_02_HydratedGlobalZoomKeepsDocumentSnapshotEligibleWhileRealPinchCancelsIt() throws {
        let localDefaults = try makeIsolatedDefaults("q61-02-local")
        let readingDefaults = try makeIsolatedDefaults("q61-02-reading")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("q61-02.md")
        try "# Doc\n".write(to: docURL, atomically: true, encoding: .utf8)
        let docPath = ReadingJourneyStore.path(docURL)
        let savedSnap = ReadingSnapshot(id: "sec-7", hash: "h7", index: 7, top: 8, scrollY: 980, zoom: 2.0)
        struct SeedEntry: Codable { var path: String; var state: ReadingSnapshot }
        let seeded = try JSONEncoder().encode([SeedEntry(path: docPath, state: savedSnap)])

        let sharedStore = SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("q61-02-shared.plist"))
        // Seed global zoom 1.5 in the isolated UserDefaults, and gate the initial deferred
        // local-preferences hydration via `localStoreArrayReaderForTesting` so it completes AFTER
        // the PreviewViewController has committed at provisional zoom 1.0 and BEFORE ReadingJourney.
        localDefaults.set(1.5, forKey: "markdownZoomLevel")
        let localEntered = DispatchSemaphore(value: 0)
        let localRelease = DispatchSemaphore(value: 0)
        defer { localRelease.signal() }
        let localPrefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: true,
            localStoreArrayReaderForTesting: { key in
                if key == "markdownScrollPositions" {
                    localEntered.signal()
                    _ = localRelease.wait(timeout: .now() + 2.0)
                }
                return nil
            }
        )
        XCTAssertEqual(localEntered.wait(timeout: .now() + 2.0), .success)

        let readingEntered = DispatchSemaphore(value: 0)
        let readingRelease = DispatchSemaphore(value: 0)
        defer { readingRelease.signal() }
        let readingStore = ReadingJourneyStore(
            defaults: readingDefaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                readingEntered.signal()
                _ = readingRelease.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 2.0
        )
        XCTAssertEqual(readingEntered.wait(timeout: .now() + 2.0), .success)
        ReadingJourneyStore.sharedOverrideForTesting = readingStore

        let vc = PreviewViewController()
        vc.appearancePreferences = localPrefs
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.markCommittedVisibleRenderForTesting()
        vc.setDocumentGenerationForTesting(10, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.setCurrentURLForTesting(docURL)

        var evaluatedZoomJS: [String] = []
        vc.webViewForTesting?.zoomJavaScriptEvaluatorForTesting = { evaluatedZoomJS.append($0) }
        var restoredSnapshots: [ReadingSnapshot] = []
        vc.readingRestoreAppliedForTesting = { restoredSnapshots.append($0) }

        let initialRev = vc.webViewForTesting?.userZoomRevision ?? 0

        // 1. Local global zoom (1.5) hydrates FIRST and posts localPreferencesHydratedNotification.
        localRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { localPrefs.localPreferencesHydrationRevision > 0 })
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            abs((vc.webViewForTesting?.readingZoom ?? 0) - 1.5) < 0.001
        })
        XCTAssertEqual(vc.webViewForTesting?.userZoomRevision, initialRev,
                       "Hydrated global zoom must NOT increment userZoomRevision")
        XCTAssertTrue(evaluatedZoomJS.contains { $0.contains("applyRestoredZoomLevel") },
                      "Hydrated global zoom must use non-interactive restore JS path")

        // 2. Document reading snapshot (zoom 2.0, scrollY 980) hydrates SECOND -> MUST WIN!
        readingRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { restoredSnapshots.count == 1 })
        XCTAssertEqual(restoredSnapshots.first?.zoom, 2.0)
        XCTAssertEqual(restoredSnapshots.first?.scrollY, 980)

        // 3. Control: a real user zoom interaction between loads MUST cancel the deferred snapshot!
        let readingEntered2 = DispatchSemaphore(value: 0)
        let readingRelease2 = DispatchSemaphore(value: 0)
        defer { readingRelease2.signal() }
        let readingStore2 = ReadingJourneyStore(
            defaults: try makeIsolatedDefaults("q61-02-reading2"),
            deferInitialLoad: true,
            initialLoaderForTesting: {
                readingEntered2.signal()
                _ = readingRelease2.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 2.0
        )
        XCTAssertEqual(readingEntered2.wait(timeout: .now() + 2.0), .success)
        ReadingJourneyStore.sharedOverrideForTesting = readingStore2

        vc.setDocumentGenerationForTesting(11, canonicalPath: docPath, appliedReadingSnapshot: false)
        restoredSnapshots.removeAll()
        vc.webViewForTesting?.recordUserZoomInteraction() // real pinch/zoom
        readingRelease2.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !readingStore2.isAwaitingInitialDiskHydration })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(restoredSnapshots.isEmpty, "Real user pinch must cancel deferred document snapshot restore")
    }

    // MARK: - Q-F03 (P2): Initial Source View completion applies pending deferred ReadingJourney restore

    @MainActor
    func testQ61_03_SourceViewCompletionAppliesDeferredReadingRestoreOnceAndRespectsUserInput() throws {
        let defaults = try makeIsolatedDefaults("q61-03")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("q61-03.md")
        try "# Line 1\n\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let docPath = ReadingJourneyStore.path(docURL)
        let savedSnap = ReadingSnapshot(id: "src-line-40", hash: "hs40", index: 40, top: 0, scrollY: 750, zoom: 1.25)
        struct SeedEntry: Codable { var path: String; var state: ReadingSnapshot }
        let seeded = try JSONEncoder().encode([SeedEntry(path: docPath, state: savedSnap)])

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }
        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 2.0
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        ReadingJourneyStore.sharedOverrideForTesting = store

        let vc = PreviewViewController()
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.setDocumentGenerationForTesting(20, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.setCurrentURLForTesting(docURL)
        vc.setPendingMarkdownForTesting("# Line 1\n\nBody\n")

        var restoredSnapshots: [ReadingSnapshot] = []
        vc.readingRestoreAppliedForTesting = { restoredSnapshots.append($0) }

        // Hold the real Source View JS completion callback while ReadingJourneyStore hydrates!
        var heldSourceCallback: ((Any?, Error?) -> Void)?
        var capturedSourceScript: String?
        vc.evalScriptRunnerForTesting = { script, cb in
            if script.contains("renderSource(") {
                capturedSourceScript = script
                heldSourceCallback = cb
            } else {
                cb(nil, nil)
            }
        }

        let sourceDone = expectation(description: "source render finished")
        vc.triggerSourceRenderForTesting { _ in sourceDone.fulfill() }
        XCTAssertTrue(waitUntil(timeout: 2.0) { heldSourceCallback != nil })
        XCTAssertNotNil(capturedSourceScript)

        // Release ReadingJourneyStore BEFORE Source View completes -> notification defers restore!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isAwaitingInitialDiskHydration })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(restoredSnapshots.isEmpty, "Must not restore before Source View commits")

        // Now complete the real Source View JS execution -> MUST apply deferred restore exactly ONCE!
        heldSourceCallback?(["ok": true, "status": "completed"], nil)
        wait(for: [sourceDone], timeout: 2.0)

        XCTAssertEqual(restoredSnapshots.count, 1, "Source View completion must apply deferred ReadingJourney snapshot")
        XCTAssertEqual(restoredSnapshots.first?.scrollY, 750)
        XCTAssertEqual(restoredSnapshots.first?.zoom, 1.25)

        // Control: genuine user input before Source completion prevents deferred restore.
        vc.setDocumentGenerationForTesting(21, canonicalPath: docPath, appliedReadingSnapshot: false)
        restoredSnapshots.removeAll()
        heldSourceCallback = nil
        let sourceDone2 = expectation(description: "source render 2 finished")
        vc.triggerSourceRenderForTesting { _ in sourceDone2.fulfill() }
        XCTAssertTrue(waitUntil(timeout: 2.0) { heldSourceCallback != nil })
        // User interacts before completion
        let userBody: [String: Any] = [
            "action": "save",
            "generation": vc.currentFeedbackScopeForTesting,
            "documentId": ReadingJourneyStore.documentID(canonicalPath: docPath),
            "state": ["id": "top", "hash": "u1", "index": 1, "top": 0.0, "scrollY": 33.0, "zoom": 1.0]
        ]
        let userRes = vc.handleReadingJourneyBodyForTesting(userBody, store: store)
        XCTAssertTrue(userRes.isUserInteraction)
        heldSourceCallback?(["ok": true, "status": "completed"], nil)
        wait(for: [sourceDone2], timeout: 2.0)
        XCTAssertTrue(restoredSnapshots.isEmpty, "Real user input must suppress deferred Source View restore")
    }

    // MARK: - Q-F04 (P2): First automatic zero-position save does not defeat legacy scroll fallback

    @MainActor
    func testQ61_04_AutomaticZeroSaveBeforeOrAfterCommitDoesNotDefeatLegacyScrollFallback() throws {
        let localDefaults = try makeIsolatedDefaults("q61-04-local")
        let readingDefaults = try makeIsolatedDefaults("q61-04-reading")
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let docURL = rootDir.appendingPathComponent("q61-04.md")
        try "# Legacy\n\nBody\n".write(to: docURL, atomically: true, encoding: .utf8)
        let docPath = ReadingJourneyStore.path(docURL)

        let sharedStore = SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("q61-04-shared.plist"))
        let localPrefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: false
        )
        localPrefs.setScrollPosition(for: docURL.path, value: 900)
        let readingStore = ReadingJourneyStore(defaults: readingDefaults, deferInitialLoad: false)
        ReadingJourneyStore.sharedOverrideForTesting = readingStore

        let vc = PreviewViewController()
        vc.appearancePreferences = localPrefs
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.markCommittedVisibleRenderForTesting()
        vc.setDocumentGenerationForTesting(30, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.setCurrentURLForTesting(docURL)

        var legacyScrolls: [Double] = []
        vc.legacyScrollAppliedForTesting = { legacyScrolls.append($0) }

        let docID = ReadingJourneyStore.documentID(canonicalPath: docPath)
        let autoZeroBody: [String: Any] = [
            "action": "save",
            "generation": vc.currentFeedbackScopeForTesting,
            "documentId": docID,
            "automatic": true,
            "state": ["id": "top", "hash": "z0", "index": 0, "top": 0.0, "scrollY": 0.0, "zoom": 1.0]
        ]

        // Case A: Automatic zero-position save arrives BEFORE legacy timer is scheduled!
        let beforeRes = vc.handleReadingJourneyBodyForTesting(autoZeroBody, store: readingStore)
        XCTAssertTrue(beforeRes.accepted)
        XCTAssertFalse(beforeRes.isUserInteraction)
        XCTAssertNil(readingStore.state(canonicalPath: docPath),
                     "Automatic zero save must be suppressed while legacy scroll fallback is unresolved")

        // Schedule the delayed legacy fallback and ALSO deliver a second automatic zero save
        // AFTER completion while the timer is still pending (Case B)!
        vc.scheduleLegacyScrollFallbackForTesting(savedScrollY: 900, url: docURL, canonicalPath: docPath, delay: 0.06)
        let duringRes = vc.handleReadingJourneyBodyForTesting(autoZeroBody, store: readingStore)
        XCTAssertTrue(duringRes.accepted)
        XCTAssertNil(readingStore.state(canonicalPath: docPath),
                     "Automatic zero save during pending legacy timer must not insert zero snapshot")

        XCTAssertTrue(waitUntil(timeout: 1.0) { legacyScrolls == [900] },
                      "Legacy scroll offset 900 must fire once even when automatic saves arrive before and after commit")

        // Control: genuine user scroll BEFORE the timer cancels legacy scroll and saves user position!
        legacyScrolls.removeAll()
        vc.setDocumentGenerationForTesting(31, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.scheduleLegacyScrollFallbackForTesting(savedScrollY: 900, url: docURL, canonicalPath: docPath, delay: 0.08)
        let userBody: [String: Any] = [
            "action": "save",
            "generation": vc.currentFeedbackScopeForTesting,
            "documentId": docID,
            "state": ["id": "p2", "hash": "u2", "index": 2, "top": 0.0, "scrollY": 250.0, "zoom": 1.0]
        ]
        let userRes = vc.handleReadingJourneyBodyForTesting(userBody, store: readingStore)
        XCTAssertTrue(userRes.isUserInteraction)
        RunLoop.main.run(until: Date().addingTimeInterval(0.14))
        XCTAssertTrue(legacyScrolls.isEmpty, "Intervening user scroll must cancel legacy fallback")
        XCTAssertEqual(readingStore.state(canonicalPath: docPath)?.scrollY, 250)
    }

    // MARK: - Q-F05 (P2): Literal <img ...> inside <textarea> / raw-text tags must not consume Quick Look image slots

    func testQ61_05_TextareaLiteralImgTagsDoNotCrowdRealImageWhilePreChildImgSurvives() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let pngData = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
            0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
            0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
            0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
            0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
            0x42, 0x60, 0x82
        ])

        var textareaLines: [String] = ["<textarea>"]
        for idx in 1...32 {
            let name = String(format: "example%02d.png", idx)
            try pngData.write(to: rootDir.appendingPathComponent(name))
            textareaLines.append("<img src=\"\(name)\">")
        }
        textareaLines.append("</textarea>")
        let photoURL = rootDir.appendingPathComponent("photo.png")
        let preImgURL = rootDir.appendingPathComponent("inside-pre.png")
        try pngData.write(to: photoURL)
        try pngData.write(to: preImgURL)

        let mdURL = rootDir.appendingPathComponent("q61-05.md")
        let markdown = textareaLines.joined(separator: "\n")
            + "\n\n<title><img src=\"example01.png\"></title>\n\n<pre><img src=\"inside-pre.png\"></pre>\n\n![real](photo.png)\n"
        try markdown.write(to: mdURL, atomically: true, encoding: .utf8)

        let analysis = MarkdownImageDataCollector.analyze(from: mdURL, content: markdown)
        XCTAssertNotNil(analysis.inlinePayload.aliases["photo.png"],
                        "Real photo.png must survive in inlinePayload and not be crowded out by <textarea> examples")
        XCTAssertNotNil(analysis.inlinePayload.aliases["inside-pre.png"],
                        "Actual child <img> inside ordinary HTML <pre> container must still be extracted")
        XCTAssertNil(analysis.inlinePayload.aliases["example01.png"],
                     "Literal <img> inside <textarea>/<title> must not consume image slots")
        let authorizedNames = Set(analysis.allowedFileURLs.map(\.lastPathComponent))
        XCTAssertTrue(authorizedNames.contains("photo.png"))
        XCTAssertTrue(authorizedNames.contains("inside-pre.png"))
        XCTAssertFalse(authorizedNames.contains("example01.png"))
    }

    // MARK: - Q-F06 (P2): Atomic setScrollPosition mutation preserves concurrently hydrated legacy positions

    @MainActor
    func testQ61_06_AtomicSetScrollPositionNeverOverwritesConcurrentlyHydratedPositions() throws {
        let defaults = try makeIsolatedDefaults("q61-06")
        let hydrationEntered = DispatchSemaphore(value: 0)
        let hydrationRelease = DispatchSemaphore(value: 0)
        defer { hydrationRelease.signal() }

        let persistedPayloadsLock = NSLock()
        var persistedPayloads: [[[String: Any]]] = []

        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let prefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("q61-06-shared.plist")),
            localStore: defaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: true,
            localStoreArrayReaderForTesting: { key in
                guard key == "markdownScrollPositions" else { return nil }
                hydrationEntered.signal()
                _ = hydrationRelease.wait(timeout: .now() + 2.0)
                return [
                    ["path": "/tmp/q61-06-A.md", "scrollY": 300.0],
                    ["path": "/tmp/q61-06-C.md", "scrollY": 600.0],
                ]
            }
        )
        prefs.localPrefsDebounceForTesting = 0.01
        prefs.localStoreWriteObserverForTesting = { key, value in
            guard key == "markdownScrollPositions", let arr = value as? [[String: Any]] else { return }
            persistedPayloadsLock.lock()
            persistedPayloads.append(arr)
            persistedPayloadsLock.unlock()
        }

        XCTAssertEqual(hydrationEntered.wait(timeout: .now() + 2.0), .success)

        // Race closing Preview B concurrently with hydration releasing on localPrefsIOQueue!
        let bgDone = expectation(description: "bg setScrollPosition")
        DispatchQueue.global(qos: .userInitiated).async {
            prefs.setScrollPosition(for: "/tmp/q61-06-B.md", value: 450.0)
            bgDone.fulfill()
        }
        hydrationRelease.signal()
        wait(for: [bgDone], timeout: 2.0)
        XCTAssertTrue(waitUntil(timeout: 2.0) { prefs.localPreferencesHydrationRevision > 0 })

        XCTAssertTrue(waitUntil(timeout: 2.0) {
            persistedPayloadsLock.lock()
            defer { persistedPayloadsLock.unlock() }
            guard let last = persistedPayloads.last else { return false }
            let paths = last.compactMap { $0["path"] as? String }
            return paths.contains("/tmp/q61-06-A.md")
                && paths.contains("/tmp/q61-06-B.md")
                && paths.contains("/tmp/q61-06-C.md")
        }, "Merged cache and writer must retain B, A, and C regardless of hydration/close lock order")
        XCTAssertEqual(prefs.getScrollPosition(for: "/tmp/q61-06-B.md"), 450.0)
        XCTAssertEqual(prefs.getScrollPosition(for: "/tmp/q61-06-A.md"), 300.0)
        XCTAssertEqual(prefs.getScrollPosition(for: "/tmp/q61-06-C.md"), 600.0)

        // Control: explicit clearScrollPositions before hydration still wins.
        let clearDefaults = try makeIsolatedDefaults("q61-06-clear")
        let clearEntered = DispatchSemaphore(value: 0)
        let clearRelease = DispatchSemaphore(value: 0)
        defer { clearRelease.signal() }
        let clearPrefs = AppearancePreference(
            sharedStore: SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("q61-06-clear-shared.plist")),
            localStore: clearDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: true,
            localStoreArrayReaderForTesting: { key in
                guard key == "markdownScrollPositions" else { return nil }
                clearEntered.signal()
                _ = clearRelease.wait(timeout: .now() + 2.0)
                return [["path": "/tmp/q61-06-A.md", "scrollY": 300.0]]
            }
        )
        clearPrefs.localPrefsDebounceForTesting = 0.01
        XCTAssertEqual(clearEntered.wait(timeout: .now() + 2.0), .success)
        clearPrefs.clearScrollPositions()
        clearRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { clearPrefs.localPreferencesHydrationRevision > 0 })
        XCTAssertNil(clearPrefs.getScrollPosition(for: "/tmp/q61-06-A.md"),
                     "Explicit clearScrollPositions before hydration must still win")
    }

    // MARK: - Q-F07 (P2): Shortening notes keeps Save Preserved Copy… visible and functional

    @MainActor
    func testQ61_07_ShorteningReportNotesKeepsPreservedConflictRecoveryButtonVisibleAndWorking() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let targetURL = rootDir.appendingPathComponent("report-conflict.md")
        let hiddenPreserved = rootDir.appendingPathComponent(".flux-preserved-\(UUID().uuidString).tmp")
        let rescuedURL = rootDir.appendingPathComponent("rescued-copy.md")
        try "competing writer bytes".write(to: hiddenPreserved, atomically: true, encoding: .utf8)

        let incident = ErrorIncident(
            kind: .renderer,
            source: .app,
            phase: .failed,
            scope: UUID(),
            environment: [:],
            settings: [:],
            stage: "q61-07"
        )
        let draft = IncidentDraft(incident)
        draft.includeDiagnostics = false
        draft.includeDocument = false

        let win = IncidentReportWindow(draft: draft)
        win.openFeedback = { _ in }
        win.onClose = {}
        win.window?.isReleasedWhenClosed = false
        defer { win.close() }

        // 1. Type 601 chars so prefill truncates and Save Report is exposed, then trigger hidden conflict.
        win.setNotesForTesting(String(repeating: "a", count: 601))
        var destinationIndex = 0
        win.saveReportDestinationProviderForTesting = {
            destinationIndex += 1
            return destinationIndex == 1 ? targetURL : rescuedURL
        }
        win.saveReportFileWriterForTesting = { _, _ in
            throw DestinationPublicationError.destinationChangedPreservingFile(
                hiddenPreserved,
                isHiddenStaging: true
            )
        }
        win.saveReportForTesting()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            win.isPreservedConflictSectionVisibleForTesting && win.preservedConflictRecoveryButtonsForTesting.count == 1
        }, "Hidden preserved conflict must display persistent recovery button")

        // 2. Shorten notes to a few words (prefill now fits; `failureActions` hides).
        win.simulateNotesEditForTesting("short note")
        XCTAssertTrue(win.isFailureActionsHiddenForTesting, "Prefill truncation row hides once notes fit")
        XCTAssertTrue(win.isPreservedConflictSectionVisibleForTesting,
                      "Unresolved conflict recovery section MUST remain visible after shortening notes")
        let recoverBtn = try XCTUnwrap(win.preservedConflictRecoveryButtonsForTesting.first)
        XCTAssertFalse(recoverBtn.isHidden)

        // 3. Click the still-visible recovery button -> rescues the displaced bytes and removes the row.
        recoverBtn.performClick(nil)
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            !win.isPreservedConflictSectionVisibleForTesting
                && FileManager.default.fileExists(atPath: rescuedURL.path)
        }, "Clicking Save Preserved Copy… after shortening notes must rescue the displaced bytes")
        XCTAssertEqual(try String(contentsOf: rescuedURL, encoding: .utf8), "competing writer bytes")
    }

    // MARK: - Q-F08 (P3): Rename during recent-history hydration preserves entry #limit (overflow backfill)

    @MainActor
    func testQ61_08_RenameDuringRecentHistoryHydrationPreservesEntryAtLimit() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urlA = rootDir.appendingPathComponent("q61-08-A.md")
        let urlB = rootDir.appendingPathComponent("q61-08-B.md")
        let urlC = rootDir.appendingPathComponent("q61-08-C.md")
        for u in [urlA, urlB, urlC] { try "# doc\n".write(to: u, atomically: true, encoding: .utf8) }
        let pathA = urlA.standardizedFileURL.path
        let pathB = urlB.standardizedFileURL.path
        let pathC = urlC.standardizedFileURL.path

        // 1. Move case (`true`) -> [B, C]
        let defaultsMove = try makeIsolatedDefaults("q61-08-move")
        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        let probeEntered = DispatchSemaphore(value: 0)
        let probeRelease = DispatchSemaphore(value: 0)
        defer {
            readRelease.signal()
            probeRelease.signal()
        }

        var writtenMove: [[String]] = []
        let historyMove = RecentDocumentHistory(
            defaults: defaultsMove,
            limit: 2,
            deferDefaultsIO: true,
            defaultsReaderForTesting: {
                readEntered.signal()
                _ = readRelease.wait(timeout: .now() + 2.0)
                return [pathA, pathC]
            }
        )
        historyMove.defaultsWriterForTesting = { writtenMove.append($0) }
        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)

        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            probeEntered.signal()
            _ = probeRelease.wait(timeout: .now() + 2.0)
            return true
        }
        historyMove.record(urlA)
        var moveFinished = false
        historyMove.recordMountedDocumentURLChange(from: urlA, to: urlB) { moveFinished = true }
        XCTAssertEqual(probeEntered.wait(timeout: .now() + 2.0), .success)

        // Release hydration BEFORE move probe completes!
        readRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !writtenMove.isEmpty })

        // Now complete the move probe -> A removed, C promoted from overflow -> [B, C]!
        probeRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { moveFinished })
        let flushMove = expectation(description: "flush move")
        historyMove.waitForPendingPersistenceAsync(timeout: 2.0) { _ in flushMove.fulfill() }
        wait(for: [flushMove], timeout: 2.0)
        XCTAssertEqual(historyMove.urls.map { $0.path }, [pathB, pathC])
        XCTAssertEqual(writtenMove.last, [pathB, pathC])

        // 2. Save As control (`false`) -> [B, A]
        let defaultsCopy = try makeIsolatedDefaults("q61-08-copy")
        let readEntered2 = DispatchSemaphore(value: 0)
        let readRelease2 = DispatchSemaphore(value: 0)
        let probeEntered2 = DispatchSemaphore(value: 0)
        let probeRelease2 = DispatchSemaphore(value: 0)
        defer {
            readRelease2.signal()
            probeRelease2.signal()
        }
        var writtenCopy: [[String]] = []
        let historyCopy = RecentDocumentHistory(
            defaults: defaultsCopy,
            limit: 2,
            deferDefaultsIO: true,
            defaultsReaderForTesting: {
                readEntered2.signal()
                _ = readRelease2.wait(timeout: .now() + 2.0)
                return [pathA, pathC]
            }
        )
        historyCopy.defaultsWriterForTesting = { writtenCopy.append($0) }
        XCTAssertEqual(readEntered2.wait(timeout: .now() + 2.0), .success)
        RecentDocumentHistory.mountedMoveClassifierForTesting = { _, _ in
            probeEntered2.signal()
            _ = probeRelease2.wait(timeout: .now() + 2.0)
            return false
        }
        historyCopy.record(urlA)
        var copyFinished = false
        historyCopy.recordMountedDocumentURLChange(from: urlA, to: urlB) { copyFinished = true }
        XCTAssertEqual(probeEntered2.wait(timeout: .now() + 2.0), .success)
        readRelease2.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !writtenCopy.isEmpty })
        probeRelease2.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { copyFinished })
        let flushCopy = expectation(description: "flush copy")
        historyCopy.waitForPendingPersistenceAsync(timeout: 2.0) { _ in flushCopy.fulfill() }
        wait(for: [flushCopy], timeout: 2.0)
        XCTAssertEqual(historyCopy.urls.map { $0.path }, [pathB, pathA])
        XCTAssertEqual(writtenCopy.last, [pathB, pathA])
    }

    // MARK: - Q-F09 (P3): First Continue click after Restore Previous Draft Notes proceeds immediately

    @MainActor
    func testQ61_09_FirstContinueClickAfterRestoreArchivedNotesOpensImmediately() {
        let incident = ErrorIncident(
            kind: .renderer,
            source: .app,
            phase: .failed,
            scope: UUID(),
            environment: [:],
            settings: [:],
            stage: "q61-09"
        )
        let draft = IncidentDraft(incident)
        draft.includeDocument = false
        draft.notes = "new job notes"
        draft.archivedUnrelatedJobNotes["older-job"] = "restored older draft notes"

        var openedNotes: [String] = []
        let win = IncidentReportWindow(draft: draft)
        win.openFeedback = { openedDraft in openedNotes.append(openedDraft.notes) }
        win.onClose = {}
        win.window?.isReleasedWhenClosed = false
        defer { win.close() }

        XCTAssertTrue(win.hasArchivedNotesRecoveryForTesting)
        win.clickRestoreArchivedNotesForTesting()
        win.triggerContinueForTesting()

        XCTAssertEqual(openedNotes, ["restored older draft notes"],
                       "First Continue click after restoring archived notes must proceed immediately with the restored text")
    }

    // MARK: - Q-F10 (P3): Copy failure in detached preserved-conflict dialog opens selectable manual-copy + save fallback

    @MainActor
    func testQ61_10_DetachedPreservedConflictCopyFailureFallsBackToSelectableTextAndSave() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let destURL = rootDir.appendingPathComponent("detached-target.md")
        let rescuedSaveURL = rootDir.appendingPathComponent("detached-resaved.md")
        let hiddenPreserved = rootDir.appendingPathComponent(".flux-detached-preserved.tmp")
        try "other writer bytes".write(to: hiddenPreserved, atomically: true, encoding: .utf8)

        let incident = ErrorIncident(
            kind: .renderer,
            source: .app,
            phase: .failed,
            scope: UUID(),
            environment: [:],
            settings: [:],
            stage: "q61-10"
        )
        let draft = IncidentDraft(incident)
        let frozenReport = "# Frozen User Report\nExact notes to preserve.\n"

        var capturedCopyAction: (() -> Void)?
        var fallbackPresentedText: String?
        var fallbackRetrySave: (() -> Void)?
        var savedFiles: [(String, URL)] = []

        IncidentNotice.detachedConflictCopyActionObserverForTesting = { copyAction in
            capturedCopyAction = copyAction
        }
        IncidentNotice.detachedManualCopyFallbackPresenterForTesting = { text, retrySave in
            fallbackPresentedText = text
            fallbackRetrySave = retrySave
        }

        let err = DestinationPublicationError.destinationChangedPreservingFile(
            hiddenPreserved,
            isHiddenStaging: true
        )
        IncidentNotice.presentDetachedSaveReportFailure(
            draft: draft,
            reportText: frozenReport,
            destination: destURL,
            error: err,
            copyWriter: { _ in false },
            destinationProvider: { rescuedSaveURL },
            fileWriter: { text, url in
                savedFiles.append((text, url))
                try text.write(to: url, atomically: true, encoding: .utf8)
            },
            detachedPresenterOverride: { _, _, _, _, _ in }
        )

        let invokeCopy = try XCTUnwrap(capturedCopyAction)
        invokeCopy()

        XCTAssertEqual(fallbackPresentedText, frozenReport,
                       "Failing pasteboard copy in detached conflict dialog must expose exact frozen report text")
        let retrySave = try XCTUnwrap(fallbackRetrySave)
        retrySave()
        XCTAssertTrue(waitUntil(timeout: 2.0) { savedFiles.count == 1 })
        XCTAssertEqual(savedFiles.first?.0, frozenReport)
        XCTAssertEqual(savedFiles.first?.1, rescuedSaveURL)
    }

    // MARK: - Q-F11 (P3): All 6 Quick Look locales quote the exact rendered Review Feedback button label

    func testQ61_11_AllSixQuickLookLocalesQuoteExactReviewFeedbackButtonLabel() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let qlBase = repoRoot.appendingPathComponent("Sources/MarkdownPreview")
        let locales = ["ar", "de", "en", "es", "fr", "zh-Hans"]
        let buttonKey = "Review Feedback…"
        let guidanceKey = "Could not copy the report. Select the text below or choose Review Feedback."

        for locale in locales {
            let stringsURL = qlBase.appendingPathComponent("\(locale).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: stringsURL) as? [String: String],
                                     "Failed to load \(stringsURL.path)")
            let buttonLabel = try XCTUnwrap(dict[buttonKey], "Missing \(buttonKey) in \(locale)")
            let guidance = try XCTUnwrap(dict[guidanceKey], "Missing \(guidanceKey) in \(locale)")
            let strippedButton = buttonLabel
                .replacingOccurrences(of: "…", with: "")
                .replacingOccurrences(of: "...", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(guidance.contains(strippedButton),
                          "Locale \(locale): guidance '\(guidance)' must quote exact button label '\(strippedButton)' (from '\(buttonLabel)')")
        }
    }
}
