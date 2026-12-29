import XCTest
import AppKit
import WebKit

final class Round60SharedAndQuickLookTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard?
    private var isolatedDefaultSuites: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "r60-ql-shared")
        PrivateFileWriter.postCommitUnlinkHookForTesting = nil
        PrivateFileWriter.postCommitRetryDelayForTesting = nil
        PrivateFileWriter.resetUnresolvedPostCommitCleanupsForTesting()
    }

    override func tearDownWithError() throws {
        PrivateFileWriter.postCommitUnlinkHookForTesting = nil
        PrivateFileWriter.postCommitRetryDelayForTesting = nil
        PrivateFileWriter.resetUnresolvedPostCommitCleanupsForTesting()
        ReadingJourneyStore.sharedOverrideForTesting = nil
        for suite in isolatedDefaultSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        isolatedDefaultSuites.removeAll()
        TestEnvironmentIsolationGuard.tearDownIfPresent(&isolation)
        try super.tearDownWithError()
    }

    private func makeIsolatedDefaults(_ suffix: String) throws -> UserDefaults {
        let suite = "Round60.\(suffix).\(UUID().uuidString)"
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

    // MARK: - Q-F01 (P2): Automatic post-render save does not overwrite saved position after watchdog or mid-prepare load

    @MainActor
    func testQ60_01_SavedReadingPositionSurvivesWatchdogExpiryAndMidPreparationHydration() throws {
        let defaults = try makeIsolatedDefaults("q60-01")
        let docPath = "/tmp/q60-01-doc.md"
        let docURL = URL(fileURLWithPath: docPath)
        let savedSnap = ReadingSnapshot(id: "sec-9", hash: "h9", index: 9, top: 24, scrollY: 820, zoom: 1.25)
        struct SeedEntry: Codable { var path: String; var state: ReadingSnapshot }
        let seeded = try JSONEncoder().encode([SeedEntry(path: docPath, state: savedSnap)])

        let loaderEntered = DispatchSemaphore(value: 0)
        let loaderRelease = DispatchSemaphore(value: 0)
        defer { loaderRelease.signal() }

        // Short watchdog (50ms) fires while physical read is STILL blocked!
        let store = ReadingJourneyStore(
            defaults: defaults,
            deferInitialLoad: true,
            initialLoaderForTesting: {
                loaderEntered.signal()
                _ = loaderRelease.wait(timeout: .now() + 2.0)
                return seeded
            },
            initialLoadTimeoutForTesting: 0.05
        )
        XCTAssertEqual(loaderEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 1.0) { !store.isInitialLoadPendingForTesting },
                      "Watchdog must clear UI-settle pending flag while physical read stays in flight")
        XCTAssertTrue(store.isAwaitingInitialDiskHydration,
                      "Store must still recognize physical disk hydration has not completed")

        let docID = ReadingJourneyStore.documentID(canonicalPath: docPath)
        let autoTopBody: [String: Any] = [
            "action": "save",
            "generation": "gen-1",
            "documentId": docID,
            "automatic": true,
            "state": ["id": "top", "hash": "t0", "index": 0, "top": 0.0, "scrollY": 0.0, "zoom": 1.0]
        ]

        // Even AFTER the watchdog fired, an automatic top-of-page save must NOT clobber the unread disk snapshot!
        let autoRes = ReadingJourneyBridge.handleBody(
            autoTopBody, webView: nil, url: docURL, canonicalPath: docPath,
            generation: "gen-1", allowNavigation: false, allowSave: true,
            allowSynchronousPathResolution: false, store: store
        )
        XCTAssertTrue(autoRes.accepted)
        XCTAssertFalse(autoRes.isUserInteraction)

        // Release physical read and confirm saved position 820 @ 1.25x survives untouched!
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { !store.isAwaitingInitialDiskHydration })
        XCTAssertEqual(store.state(canonicalPath: docPath)?.scrollY, 820)
        XCTAssertEqual(store.state(canonicalPath: docPath)?.zoom, 1.25)

        // Now verify mid-preparation hydration in PreviewViewController applies pending restore on commit!
        ReadingJourneyStore.sharedOverrideForTesting = store
        let vc = PreviewViewController()
        _ = vc.view
        vc.setWebViewLoadedForTesting(true)
        vc.setDocumentGenerationForTesting(7, canonicalPath: docPath, appliedReadingSnapshot: false)
        var restoredSnapshots: [ReadingSnapshot] = []
        vc.readingRestoreAppliedForTesting = { snap in restoredSnapshots.append(snap) }

        // ReadingJourney notification arrives BEFORE DOM commit -> must defer, then apply on commit!
        vc.triggerReadingJourneyChangedForTesting()
        XCTAssertTrue(restoredSnapshots.isEmpty, "Must wait until render commits before restoring")

        vc.commitDOMGenerationAndApplyDeferredRestoreForTesting(generation: "gen-mid")
        XCTAssertEqual(restoredSnapshots.count, 1)
        XCTAssertEqual(restoredSnapshots.first?.scrollY, 820)
        XCTAssertEqual(restoredSnapshots.first?.zoom, 1.25)

        // Genuine user scroll still wins!
        let userBody: [String: Any] = [
            "action": "save",
            "generation": "gen-1",
            "documentId": docID,
            "state": ["id": "sec-12", "hash": "h12", "index": 12, "top": 10.0, "scrollY": 1440.0, "zoom": 1.5]
        ]
        let userRes = ReadingJourneyBridge.handleBody(
            userBody, webView: nil, url: docURL, canonicalPath: docPath,
            generation: "gen-1", allowNavigation: false, allowSave: true,
            allowSynchronousPathResolution: false, store: store
        )
        XCTAssertTrue(userRes.accepted)
        XCTAssertTrue(userRes.isUserInteraction)
        XCTAssertEqual(store.state(canonicalPath: docPath)?.scrollY, 1440)
    }

    // MARK: - Q-F02 (P2): Queued legacy scroll cannot undo a late ReadingJourney restore

    @MainActor
    func testQ60_02_QueuedLegacyScrollCancelledWhenLateReadingSnapshotRestores() throws {
        let defaults = try makeIsolatedDefaults("q60-02")
        let docPath = "/tmp/q60-02-doc.md"
        let docURL = URL(fileURLWithPath: docPath)
        let savedSnap = ReadingSnapshot(id: "sec-8", hash: "h8", index: 8, top: 16, scrollY: 820, zoom: 1.25)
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
        vc.setDocumentGenerationForTesting(3, canonicalPath: docPath, appliedReadingSnapshot: false)

        var restoredSnapshots: [ReadingSnapshot] = []
        var legacyScrolls: [Double] = []
        vc.readingRestoreAppliedForTesting = { restoredSnapshots.append($0) }
        vc.legacyScrollAppliedForTesting = { legacyScrolls.append($0) }

        // Schedule delayed legacy scroll (120) while ReadingJourneyStore is still hydrating
        vc.scheduleLegacyScrollFallbackForTesting(savedScrollY: 120, url: docURL, canonicalPath: docPath, delay: 0.08)

        // Release ReadingJourneyStore BEFORE the 80ms legacy timer fires
        loaderRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 1.0) { restoredSnapshots.count == 1 })
        XCTAssertEqual(restoredSnapshots.first?.scrollY, 820)

        // Wait past the legacy timer deadline and assert NO legacy scroll overrode 820
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertTrue(legacyScrolls.isEmpty, "Queued legacy scroll (120) must be cancelled after ReadingJourney restore (820)")

        // Positive control: when NO ReadingJourney snapshot exists, legacy scroll STILL runs!
        let emptyStore = ReadingJourneyStore(defaults: try makeIsolatedDefaults("q60-02-empty"), deferInitialLoad: false)
        ReadingJourneyStore.sharedOverrideForTesting = emptyStore
        vc.setDocumentGenerationForTesting(4, canonicalPath: docPath, appliedReadingSnapshot: false)
        vc.scheduleLegacyScrollFallbackForTesting(savedScrollY: 120, url: docURL, canonicalPath: docPath, delay: 0.04)
        XCTAssertTrue(waitUntil(timeout: 1.0) { legacyScrolls == [120] },
                      "Legacy scroll control must still apply when no ReadingJourney snapshot exists")
    }

    // MARK: - Q-F03 (P2): Quit barrier covers baseline hydration reconciliation and merged write

    @MainActor
    func testQ60_03_QuitFlushWaitsForReconciledMergedWriteAndClearStillWins() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urlA = rootDir.appendingPathComponent("q60-A.md")
        let urlB = rootDir.appendingPathComponent("q60-B.md")
        let urlC = rootDir.appendingPathComponent("q60-C.md")
        for u in [urlA, urlB, urlC] { try "# doc\n".write(to: u, atomically: true, encoding: .utf8) }

        let defaults = try makeIsolatedDefaults("q60-03")
        let readEntered = DispatchSemaphore(value: 0)
        let readRelease = DispatchSemaphore(value: 0)
        let writeRelease = DispatchSemaphore(value: 0)
        defer {
            readRelease.signal()
            writeRelease.signal()
        }

        var writtenSnapshots: [[String]] = []
        var writeDidEnter = false
        let writeLock = NSLock()
        let hist = RecentDocumentHistory(
            defaults: defaults,
            deferDefaultsIO: true,
            defaultsReaderForTesting: {
                readEntered.signal()
                _ = readRelease.wait(timeout: .now() + 2.0)
                return [urlA.standardizedFileURL.path, urlB.standardizedFileURL.path]
            }
        )
        hist.defaultsWriterForTesting = { paths in
            writeLock.lock()
            writeDidEnter = true
            writeLock.unlock()
            _ = writeRelease.wait(timeout: .now() + 2.0)
            writeLock.lock()
            writtenSnapshots.append(paths)
            writeLock.unlock()
            defaults.set(paths, forKey: "FluxRecentDocumentPaths.v1")
        }

        XCTAssertEqual(readEntered.wait(timeout: .now() + 2.0), .success)
        hist.record(urlC)
        XCTAssertTrue(hist.hasPendingPersistence, "Pre-hydration edit must keep hasPendingPersistence true")

        var flushResult: Bool?
        hist.waitForPendingPersistenceAsync(timeout: 2.0) { ok in
            flushResult = ok
        }

        // Release baseline read; pump MainActor so hydration reconciles and enqueues merged write [C, A, B].
        readRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            writeLock.lock(); defer { writeLock.unlock() }
            return writeDidEnter
        })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNil(flushResult, "Quit flush MUST NOT succeed before the merged [C, A, B] write finishes")

        writeRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { flushResult == true })
        writeLock.lock()
        let finalWritten = writtenSnapshots
        writeLock.unlock()
        XCTAssertEqual(finalWritten.count, 1, "Must write ONLY the reconciled merged list, never an incomplete [C] slice")
        XCTAssertEqual(
            finalWritten.last?.map { URL(fileURLWithPath: $0).lastPathComponent },
            ["q60-C.md", "q60-A.md", "q60-B.md"]
        )

        // Concurrent clear() before hydration still wins and writes []
        let defaultsClear = try makeIsolatedDefaults("q60-03-clear")
        let readClearEntered = DispatchSemaphore(value: 0)
        let readClearRelease = DispatchSemaphore(value: 0)
        defer { readClearRelease.signal() }
        let histClear = RecentDocumentHistory(
            defaults: defaultsClear,
            deferDefaultsIO: true,
            defaultsReaderForTesting: {
                readClearEntered.signal()
                _ = readClearRelease.wait(timeout: .now() + 2.0)
                return [urlA.standardizedFileURL.path, urlB.standardizedFileURL.path]
            }
        )
        XCTAssertEqual(readClearEntered.wait(timeout: .now() + 2.0), .success)
        histClear.record(urlC)
        histClear.clear()
        var clearFlushOK: Bool?
        histClear.waitForPendingPersistenceAsync(timeout: 2.0) { clearFlushOK = $0 }
        readClearRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 2.0) { clearFlushOK == true })
        XCTAssertEqual(defaultsClear.stringArray(forKey: "FluxRecentDocumentPaths.v1"), [])
    }

    // MARK: - Q-F04 (P2): Explicitly stored empty [] tombstone blocks late startup migration

    @MainActor
    func testQ60_04_ExplicitlyStoredEmptyRecentListBlocksMigrationInBothOrders() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let urlA = rootDir.appendingPathComponent("q60-04-A.md")
        let urlB = rootDir.appendingPathComponent("q60-04-B.md")
        for u in [urlA, urlB] { try "# doc\n".write(to: u, atomically: true, encoding: .utf8) }

        // Case 1: Stored `[]` hydrates FIRST, then migrate([A, B]) runs -> MUST stay empty!
        let defaultsEmpty = try makeIsolatedDefaults("q60-04-empty")
        defaultsEmpty.set([String](), forKey: "FluxRecentDocumentPaths.v1")
        let histHydratedFirst = RecentDocumentHistory(defaults: defaultsEmpty, deferDefaultsIO: true)
        XCTAssertTrue(waitUntil(timeout: 2.0) { !histHydratedFirst.hasPendingPersistence })
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        histHydratedFirst.migrate([urlA, urlB])
        XCTAssertTrue(histHydratedFirst.urls.isEmpty,
                      "Explicitly stored [] tombstone must NOT be repopulated when migrate() arrives after hydration")
        XCTAssertEqual(defaultsEmpty.stringArray(forKey: "FluxRecentDocumentPaths.v1"), [])

        // Case 2: Missing key hydrates FIRST, then migrate([A, B]) runs -> MUST migrate!
        let defaultsMissing = try makeIsolatedDefaults("q60-04-missing")
        let histMissing = RecentDocumentHistory(defaults: defaultsMissing, deferDefaultsIO: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        histMissing.migrate([urlA, urlB])
        var migratedFlush = false
        histMissing.waitForPendingPersistenceAsync(timeout: 2.0) { migratedFlush = $0 }
        XCTAssertTrue(waitUntil(timeout: 2.0) { migratedFlush })
        XCTAssertEqual(histMissing.urls.map(\.lastPathComponent), ["q60-04-A.md", "q60-04-B.md"])
    }

    // MARK: - Q-F05 (P2): Selecting System refreshes macOS theme after override and late slow read

    @MainActor
    func testQ60_05_SystemThemeRefreshesAfterOverrideChangeAndLateWatchdogCompletion() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let localDefaults = try makeIsolatedDefaults("q60-05-local")
        let sharedStore = SharedPreferenceStore(fileURL: rootDir.appendingPathComponent("q60-05-shared.plist"))
        let styleLock = NSLock()
        var currentOSStyle: String? = nil // Light initially
        var blockStyleRead = false
        let lateReadEntered = DispatchSemaphore(value: 0)
        let lateReadRelease = DispatchSemaphore(value: 0)
        defer { lateReadRelease.signal() }

        let prefs = AppearancePreference(
            sharedStore: sharedStore,
            localStore: localDefaults,
            migrateFromAppGroup: false,
            reportSaveFailures: false,
            deferLocalStoreIO: true
        )
        prefs.localStoreStringReaderForTesting = { key in
            guard key == "AppleInterfaceStyle" else { return nil }
            styleLock.lock()
            let shouldBlock = blockStyleRead
            styleLock.unlock()
            if shouldBlock {
                lateReadEntered.signal()
                _ = lateReadRelease.wait(timeout: .now() + 2.0)
            }
            styleLock.lock()
            defer { styleLock.unlock() }
            return currentOSStyle
        }
        prefs.hydrateLocalPreferencesAsync()
        XCTAssertTrue(waitUntil(timeout: 2.0) { prefs.hasHydratedLocalPreferences })

        let vc = PreviewViewController()
        vc.appearancePreferences = prefs
        _ = vc.view
        var appliedThemes: [String] = []
        vc.systemAppearanceReappliedThemeForTesting = { appliedThemes.append($0) }

        // 1. Cycle System -> Light explicit override
        vc.triggerToggleThemeForTesting()
        XCTAssertEqual(vc.effectiveAppearanceModeForTesting, .light)
        XCTAssertEqual(vc.currentResolvedThemeForTesting, "light")

        // 2. macOS changes to Dark WHILE Light override is active
        styleLock.lock()
        currentOSStyle = "Dark"
        styleLock.unlock()
        vc.triggerSystemAppearanceChangeForTesting()
        XCTAssertTrue(waitUntil(timeout: 1.0) { prefs.cachedSystemInterfaceStyle == "Dark" },
                      "System notification must refresh cached macOS style even during explicit Light override")
        XCTAssertEqual(vc.effectiveAppearanceModeForTesting, .light, "Explicit override must remain untouched")

        // 3. Cycle Light -> Dark -> System -> must immediately resolve Dark!
        vc.triggerToggleThemeForTesting()
        XCTAssertEqual(vc.effectiveAppearanceModeForTesting, .dark)
        vc.triggerToggleThemeForTesting()
        XCTAssertEqual(vc.effectiveAppearanceModeForTesting, .system)
        XCTAssertEqual(vc.currentResolvedThemeForTesting, "dark")

        // 4. Slow read exceeding watchdog deadline: OS flips back to Light, watchdog delivers stale Dark,
        //    then late read completes and posts systemInterfaceStyleDidChangeNotification -> updates to Light!
        styleLock.lock()
        currentOSStyle = nil
        blockStyleRead = true
        styleLock.unlock()
        appliedThemes.removeAll()

        var watchdogValue: String? = "unset"
        prefs.refreshSystemInterfaceStyleAsync(timeout: 0.04) { val in
            watchdogValue = val
        }
        XCTAssertEqual(lateReadEntered.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(waitUntil(timeout: 1.0) { watchdogValue == "Dark" },
                      "Watchdog delivers stale cached value before slow read returns")

        lateReadRelease.signal()
        XCTAssertTrue(waitUntil(timeout: 1.0) { appliedThemes.last == "light" },
                      "Late authoritative system style read must update System-mode view after watchdog expiry")
        XCTAssertEqual(vc.currentResolvedThemeForTesting, "light")
    }

    // MARK: - Q-F06 (P2): BOM-only tail cut is NOT labeled as a tail excerpt or 52pt footer

    @MainActor
    func testQ60_06_BOMOnlyTailCutIsFullDocumentNotTailExcerpt() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let utf8File = rootDir.appendingPathComponent("q60-06-utf8-bom.md")
        let utf16File = rootDir.appendingPathComponent("q60-06-utf16-bom.md")
        let realTailFile = rootDir.appendingPathComponent("q60-06-real-tail.md")

        // UTF-8 BOM (3 bytes) + exact 2 MiB body -> cut=3, startByte=3, omitsLeadingContent=false!
        var utf8Data = Data([0xEF, 0xBB, 0xBF])
        let header = "# Title\n\n```mermaid\ninvalid\n```\n\n"
        let padCount = MarkdownPreviewPolicy.previewLimit - header.utf8.count
        utf8Data.append(Data(header.utf8))
        utf8Data.append(Data(repeating: 0x61, count: padCount)) // 'a'
        try utf8Data.write(to: utf8File)

        let utf8Snap = try PreviewFileReader.readTail(utf8File, window: MarkdownPreviewPolicy.previewLimit)
        XCTAssertEqual(utf8Snap.startByte, 3)
        XCTAssertFalse(utf8Snap.omitsLeadingContent, "BOM-only cut must NOT omit leading content")

        let vc = PreviewViewController()
        _ = vc.view
        vc.applyWindowForTesting(utf8Snap)
        XCTAssertFalse(vc.displayedShowsTailOrIncompleteForTesting,
                       "BOM-only full document must NOT reserve 52pt tail footer")
        XCTAssertEqual(vc.feedbackWindowScopeForTesting(url: utf8File, snapshot: utf8Snap), .full,
                       "BOM-only full document must have FeedbackPreviewWindowScope .full, NOT .tail")

        // UTF-16LE BOM (2 bytes) + exact 2 MiB body -> cut=2, startByte=2, omitsLeadingContent=false
        let utf16Header = "# Heading\n\nBody\n"
        let utf16HeaderData = utf16Header.data(using: .utf16LittleEndian)!
        let utf16PadChars = (MarkdownPreviewPolicy.previewLimit - utf16HeaderData.count) / 2
        var utf16Data = Data([0xFF, 0xFE])
        utf16Data.append(utf16HeaderData)
        utf16Data.append(String(repeating: "a", count: utf16PadChars).data(using: .utf16LittleEndian)!)
        try utf16Data.write(to: utf16File)
        let utf16Snap = try PreviewFileReader.readTail(utf16File, window: MarkdownPreviewPolicy.previewLimit)
        XCTAssertEqual(utf16Snap.startByte, 2)
        XCTAssertFalse(utf16Snap.omitsLeadingContent)
        XCTAssertEqual(vc.feedbackWindowScopeForTesting(url: utf16File, snapshot: utf16Snap), .full)

        // Control: real omitted leading line MUST still be `.tail` and show tail footer!
        let realTailContent = "First omitted line\n\n" + String(repeating: "x", count: MarkdownPreviewPolicy.previewLimit)
        try realTailContent.write(to: realTailFile, atomically: true, encoding: .utf8)
        let realTailSnap = try PreviewFileReader.readTail(realTailFile, window: MarkdownPreviewPolicy.previewLimit)
        XCTAssertTrue(realTailSnap.omitsLeadingContent)
        vc.applyWindowForTesting(realTailSnap)
        XCTAssertTrue(vc.displayedShowsTailOrIncompleteForTesting)
        XCTAssertEqual(vc.feedbackWindowScopeForTesting(url: realTailFile, snapshot: realTailSnap), .tail)
    }

    // MARK: - Q-F07, Q-F08, Q-F09: Table-cell backtick isolation, <textarea> HTML block, 999-code-point ref labels

    func testQ60_07_08_09_ImageScannerTableCellsTextareaAndUnicodeReferenceLabels() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let imgURL = rootDir.appendingPathComponent("ok.png")
        let fakeURL = rootDir.appendingPathComponent("fake.png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try pngBytes.write(to: imgURL)
        try pngBytes.write(to: fakeURL)
        let mdURL = rootDir.appendingPathComponent("doc.md")
        try "# doc\n".write(to: mdURL, atomically: true, encoding: .utf8)

        // Q-F07: Backticks in separate GFM table cells do NOT mask middle-cell image; same-cell code span STILL masks!
        let tableMD = """
        | A | B | C |
        |---|---|---|
        | ` | ![cat](ok.png) | ` |
        | `![masked](fake.png)` | a\\|b ` | text |
        """
        let tableRes = MarkdownImageDataCollector.analyze(from: mdURL, content: tableMD, readableRoots: [rootDir])
        XCTAssertTrue(tableRes.allowedFileURLs.contains(imgURL.standardizedFileURL.resolvingSymlinksInPath()),
                      "Q-F07: Image in middle table cell must be discovered despite stray backticks in sibling cells")
        XCTAssertFalse(tableRes.allowedFileURLs.contains(fakeURL.standardizedFileURL.resolvingSymlinksInPath()),
                       "Q-F07 control: Same-cell code span must remain masked")

        // Q-F08: Literal triple backtick inside <textarea> / <script> / <style> closes on matching tag, NOT as unclosed fence
        for tag in ["textarea", "script", "style", "pre"] {
            let htmlMD = """
            <\(tag)>
            ```
            </\(tag)>

            ![cat](ok.png)
            """
            let res = MarkdownImageDataCollector.analyze(from: mdURL, content: htmlMD, readableRoots: [rootDir])
            XCTAssertTrue(res.allowedFileURLs.contains(imgURL.standardizedFileURL.resolvingSymlinksInPath()),
                          "Q-F08: Image after </\(tag)> must be discovered")
        }
        // Control: actual unclosed fence STILL suppresses later images
        let unclosedFence = "```\n![fake](fake.png)\n"
        let fenceRes = MarkdownImageDataCollector.analyze(from: mdURL, content: unclosedFence, readableRoots: [rootDir])
        XCTAssertFalse(fenceRes.allowedFileURLs.contains(fakeURL.standardizedFileURL.resolvingSymlinksInPath()))

        // Q-F09: Reference labels bounded by 999 Unicode code points (not 1024 UTF-16 units)
        let label520 = String(repeating: "\u{1F600}", count: 520) // 520 code points, 1040 UTF-16 units
        let label999 = String(repeating: "\u{1F600}", count: 999) // 999 code points, 1998 UTF-16 units
        let label1000 = String(repeating: "\u{1F600}", count: 1000) // 1000 code points -> invalid per CommonMark

        let md520 = "![test][\(label520)]\n\n[\(label520)]: ok.png\n"
        let res520 = MarkdownImageDataCollector.analyze(from: mdURL, content: md520, readableRoots: [rootDir])
        XCTAssertTrue(res520.allowedFileURLs.contains(imgURL.standardizedFileURL.resolvingSymlinksInPath()),
                      "Q-F09: 520-emoji (1040 UTF-16 units) explicit reference label must resolve")

        let mdCollapsed = "![\(label520)][]\n\n[\(label520)]: ok.png\n"
        let resCollapsed = MarkdownImageDataCollector.analyze(from: mdURL, content: mdCollapsed, readableRoots: [rootDir])
        XCTAssertTrue(resCollapsed.allowedFileURLs.contains(imgURL.standardizedFileURL.resolvingSymlinksInPath()),
                      "Q-F09: 520-emoji collapsed reference label must resolve")

        let md999 = "![test][\(label999)]\n\n[\(label999)]: ok.png\n"
        let res999 = MarkdownImageDataCollector.analyze(from: mdURL, content: md999, readableRoots: [rootDir])
        XCTAssertTrue(res999.allowedFileURLs.contains(imgURL.standardizedFileURL.resolvingSymlinksInPath()),
                      "Q-F09: 999-code-point reference label must resolve")

        let md1000 = "![test][\(label1000)]\n\n[\(label1000)]: fake.png\n"
        let res1000 = MarkdownImageDataCollector.analyze(from: mdURL, content: md1000, readableRoots: [rootDir])
        XCTAssertFalse(res1000.allowedFileURLs.contains(fakeURL.standardizedFileURL.resolvingSymlinksInPath()),
                       "Q-F09 control: 1000-code-point reference label must be rejected")
    }

    // MARK: - Q-F10 (P3): Production automatic retry cleans up failed post-commit staging file while preserving replacements

    @MainActor
    func testQ60_10_ProductionAutomaticRetryCleansUpStagingFileAndPreservesReplacement() throws {
        let rootDir = try XCTUnwrap(isolation).rootDirectory
        let destURL = rootDir.appendingPathComponent("q60-10-report.md")
        try Data("# Old\n".utf8).write(to: destURL)
        let approved = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: destURL))

        // Case 1: Transient unlink failure is automatically retried in production WITHOUT calling retry helper!
        let failLock1 = NSLock()
        var failUnlink1 = true
        PrivateFileWriter.postCommitRetryDelayForTesting = 0.03
        PrivateFileWriter.postCommitUnlinkHookForTesting = { url in
            failLock1.lock()
            let shouldFail = failUnlink1
            failLock1.unlock()
            if shouldFail {
                errno = EIO
                return -1
            }
            return url.withUnsafeFileSystemRepresentation { p in
                guard let p else { errno = EINVAL; return -1 }
                return Darwin.unlink(p)
            }
        }

        _ = try PrivateFileWriter.writeAtomicWithExpectation(
            Data("# New\n".utf8),
            to: destURL,
            expectation: .replaceExisting(approved)
        )
        let leftover = try XCTUnwrap(PrivateFileWriter.unresolvedPostCommitCleanupURLs.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: leftover.path))

        // Lift transient EIO and wait for automatic background retry to remove the leftover file on its own!
        failLock1.lock()
        failUnlink1 = false
        failLock1.unlock()
        XCTAssertTrue(waitUntil(timeout: 2.0) {
            !FileManager.default.fileExists(atPath: leftover.path)
                && PrivateFileWriter.unresolvedPostCommitCleanupURLs.isEmpty
        }, "Q-F10: Production automatic retry must remove the leftover staging file without test-invoked helper")
        XCTAssertEqual(try Data(contentsOf: destURL), Data("# New\n".utf8))

        // Case 2: If the hidden path is independently replaced BEFORE retry fires, replacement survives!
        let dest2 = rootDir.appendingPathComponent("q60-10-replace.md")
        try Data("# Old2\n".utf8).write(to: dest2)
        let approved2 = try XCTUnwrap(PrivateFileWriter.lstatRevision(at: dest2))
        let hookLock = NSLock()
        var failUnlink = true
        PrivateFileWriter.postCommitRetryDelayForTesting = 0.08
        PrivateFileWriter.postCommitUnlinkHookForTesting = { url in
            hookLock.lock()
            let f = failUnlink
            hookLock.unlock()
            if f {
                errno = EIO
                return -1
            }
            return url.withUnsafeFileSystemRepresentation { p in
                guard let p else { errno = EINVAL; return -1 }
                return Darwin.unlink(p)
            }
        }
        _ = try PrivateFileWriter.writeAtomicWithExpectation(
            Data("# New2\n".utf8),
            to: dest2,
            expectation: .replaceExisting(approved2)
        )
        let leftover2 = try XCTUnwrap(PrivateFileWriter.unresolvedPostCommitCleanupURLs.first)
        // Replace `leftover2` with a brand-new inode (different identity!) before automatic retry fires
        try FileManager.default.removeItem(at: leftover2)
        let replacementBytes = Data("unrelated-user-file".utf8)
        try replacementBytes.write(to: leftover2, options: .atomic)
        hookLock.lock()
        failUnlink = false
        hookLock.unlock()

        XCTAssertTrue(waitUntil(timeout: 2.0) { PrivateFileWriter.unresolvedPostCommitCleanupURLs.isEmpty })
        XCTAssertTrue(FileManager.default.fileExists(atPath: leftover2.path),
                      "Q-F10: Independently replaced file at hidden staging path must survive automatic retry")
        XCTAssertEqual(try Data(contentsOf: leftover2), replacementBytes)
    }
}
