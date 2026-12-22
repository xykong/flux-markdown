import AppKit
import XCTest

final class HostNavigationAndOpsTests: XCTestCase {

    // MARK: - N01, N02, N03: Link routing, percent-decoding, fragments, and symlink traversal

    func testLinkNavigationDecodesEncodedDelimitersAndFragmentsAndRoutesSchemesCaseInsensitively() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nav-n01-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let baseDoc = dir.appendingPathComponent("index.md")
        let hashFile = dir.appendingPathComponent("topics#A.md")
        let leadingHashFile = dir.appendingPathComponent("#index.md")
        try "# Topics".write(to: hashFile, atomically: true, encoding: .utf8)
        try "# Leading Hash".write(to: leadingHashFile, atomically: true, encoding: .utf8)

        // N01: file:/// URL with %23 keeps literal # in filename instead of truncating as fragment.
        let encodedFileURL = "file://\(dir.path)/topics%23A.md#%E4%B8%AD%E6%96%87"
        let fileTarget = try XCTUnwrap(LinkNavigation.resolveLocalLink(href: encodedFileURL, relativeTo: baseDoc))
        XCTAssertEqual(fileTarget.url.path, hashFile.path)
        XCTAssertEqual(fileTarget.fragment, "中文")
        XCTAssertEqual(LinkNavigation.action(for: fileTarget), .openFluxMarkdown(.anchor("中文")))

        // N01: Relative %23index.md is a literal filename, not a same-document anchor.
        let leadingTarget = try XCTUnwrap(LinkNavigation.resolveLocalLink(href: "%23index.md", relativeTo: baseDoc))
        XCTAssertEqual(leadingTarget.url.path, leadingHashFile.path)

        // N02: mailto:, uppercase HTTPS://, and protocol-relative // route externally, never locally.
        if case .externalURL(let mailURL) = LinkNavigation.routeHref("mailto:contact@example.org", relativeTo: baseDoc) {
            XCTAssertEqual(mailURL.scheme?.lowercased(), "mailto")
        } else {
            XCTFail("Expected mailto: to route externally")
        }
        if case .externalURL(let httpsURL) = LinkNavigation.routeHref("HTTPS://example.org/guide.md", relativeTo: baseDoc) {
            XCTAssertEqual(httpsURL.host, "example.org")
        } else {
            XCTFail("Expected uppercase HTTPS:// to route externally")
        }
        if case .externalURL(let protoRel) = LinkNavigation.routeHref("//example.org/docs/a.md", relativeTo: baseDoc) {
            XCTAssertEqual(protoRel.absoluteString, "https://example.org/docs/a.md")
        } else {
            XCTFail("Expected protocol-relative // URL to normalize to https")
        }
        if case .unsupportedScheme(let raw) = LinkNavigation.routeHref("ftp://example.org/file.md", relativeTo: baseDoc) {
            XCTAssertEqual(raw, "ftp://example.org/file.md")
        } else {
            XCTFail("Expected unknown URI scheme to return .unsupportedScheme instead of resolving locally")
        }

        // N03: Symlink directory followed by `..` uses POSIX symlink traversal (`archive/v2/../index.md` -> `archive/index.md`).
        let archiveDir = dir.appendingPathComponent("archive", isDirectory: true)
        let archiveV2 = archiveDir.appendingPathComponent("v2", isDirectory: true)
        let docsDir = dir.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveV2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        let archiveIndex = archiveDir.appendingPathComponent("index.md")
        let docsIndex = docsDir.appendingPathComponent("index.md")
        try "ARCHIVE".write(to: archiveIndex, atomically: true, encoding: .utf8)
        try "DOCS".write(to: docsIndex, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: docsDir.appendingPathComponent("current"), withDestinationURL: archiveV2)

        let fromDoc = docsDir.appendingPathComponent("start.md")
        let symlinkTarget = try XCTUnwrap(LinkNavigation.resolveLocalLink(href: "current/../index.md", relativeTo: fromDoc))
        XCTAssertEqual(symlinkTarget.url.resolvingSymlinksInPath().path, archiveIndex.resolvingSymlinksInPath().path)
    }

    // MARK: - N04: Strict DocumentOpenRequest URL validation

    func testDocumentOpenRequestRejectsWrongHostExtraPathAndUnknownParams() {
        XCTAssertNil(DocumentOpenRequest(url: URL(string: "markdownpreview://other?path=/tmp/a.md")!))
        XCTAssertNil(DocumentOpenRequest(url: URL(string: "markdownpreview://open/extra?path=/tmp/a.md")!))
        XCTAssertNil(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=/tmp/a.md&unexpected=1")!))
        XCTAssertNotNil(DocumentOpenRequest(url: URL(string: "markdownpreview://open?path=/tmp/a.md&find=1")!))
    }

    // MARK: - N05 & N06: ReadingJourney history cap & navigation cancellation

    func testReadingJourneyCapsCrossDocumentHistoryAt100AndCancelsStaleNavigate() throws {
        let suite = "ReadingJourneyCap.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ReadingJourneyStore(defaults: defaults)
        for i in 0..<150 {
            let url = URL(fileURLWithPath: "/tmp/journey-\(i).md")
            store.jump(in: url, from: .initial, to: ReadingSnapshot(id: "h\(i)", hash: "", index: i, top: 10, scrollY: 100, zoom: 1.0))
        }
        XCTAssertLessThanOrEqual(store.history.count, 100)
        XCTAssertEqual(store.cursor, store.history.count - 1)

        // N05: A slow navigate() invalidated by a newer jump() must not reopen or corrupt cursor.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rj-n05-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileA = dir.appendingPathComponent("a.md")
        let fileB = dir.appendingPathComponent("b.md")
        let fileC = dir.appendingPathComponent("c.md")
        try "A".write(to: fileA, atomically: true, encoding: .utf8)
        try "B".write(to: fileB, atomically: true, encoding: .utf8)
        try "C".write(to: fileC, atomically: true, encoding: .utf8)

        final class DelayedController: DocumentOpening {
            var pendingCompletion: ((NSDocument?, Bool, (any Error)?) -> Void)?
            var openedURLs: [URL] = []
            var onOpen: (() -> Void)?
            func openDocument(_ sender: Any?) {}
            func openDocument(withContentsOf url: URL, display displayDocument: Bool, completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
                openedURLs.append(url)
                pendingCompletion = completionHandler
                onOpen?()
            }
        }

        // R2-52 Case 1: Pre-resolution cancellation — jump to C before async resolve returns.
        let navStorePre = ReadingJourneyStore(defaults: defaults)
        navStorePre.followedLink(from: fileA, state: .initial, to: fileB)
        let preController = DelayedController()
        navStorePre.navigate(-1, from: fileB, state: .initial, controller: preController)
        navStorePre.followedLink(from: fileB, state: .initial, to: fileC)
        let preCursor = navStorePre.cursor
        let preDrained = expectation(description: "wait pre-resolution drain")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { preDrained.fulfill() }
        wait(for: [preDrained], timeout: 2)
        XCTAssertTrue(preController.openedURLs.isEmpty, "Pre-resolution jump must prevent stale openDocument invocation")
        XCTAssertEqual(navStorePre.cursor, preCursor)

        // R2-52 Case 2: Post-open cancellation — WAIT for openDocument to be captured, THEN jump to C,
        // and deliver late failure & late success callbacks asserting cursor stays at C.
        let navStore = ReadingJourneyStore(defaults: defaults)
        navStore.followedLink(from: fileA, state: .initial, to: fileB)
        let cursorBeforeBack = navStore.committedCursor
        let controller = DelayedController()
        let openCaptured = expectation(description: "openDocument captured before jump")
        controller.onOpen = { openCaptured.fulfill() }
        navStore.navigate(-1, from: fileB, state: .initial, controller: controller)
        XCTAssertEqual(navStore.committedCursor, cursorBeforeBack)
        wait(for: [openCaptured], timeout: 2)
        let staleCompletion = try XCTUnwrap(controller.pendingCompletion)

        // User jumps to C while openDocument for A is in flight.
        navStore.followedLink(from: fileB, state: .initial, to: fileC)
        let cursorAtC = navStore.cursor

        // Delivering late failure OR late success must NOT overwrite cursorAtC.
        staleCompletion(nil, false, CocoaError(.fileReadNoSuchFile))
        XCTAssertEqual(navStore.cursor, cursorAtC)
        staleCompletion(nil, false, nil)
        XCTAssertEqual(navStore.cursor, cursorAtC)
    }

    // MARK: - N08: Control-Tab honors user menu key-binding overrides

    @MainActor
    func testControlTabInterceptionRespectsReboundShortcuts() {
        let mainMenu = NSMenu()
        let windowTop = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "Window")
        let nextRecent = NSMenuItem(title: "Show Next Recent Tab", action: #selector(TabMRUController.selectNextRecentTab(_:)), keyEquivalent: "\t")
        nextRecent.keyEquivalentModifierMask = [.control]
        windowMenu.addItem(nextRecent)
        windowTop.submenu = windowMenu
        mainMenu.addItem(windowTop)

        XCTAssertTrue(DocumentMenuPolicy.shouldInterceptControlTab(backward: false, in: mainMenu))

        // If user rebound Show Next Recent Tab away from Control-Tab (e.g. Option-K), yield to AppKit.
        nextRecent.keyEquivalent = "k"
        nextRecent.keyEquivalentModifierMask = [.option]
        XCTAssertFalse(DocumentMenuPolicy.shouldInterceptControlTab(backward: false, in: mainMenu))
    }

    // MARK: - N09: User drag/live-resize cancels pending WindowAccessor frame restore

    @MainActor
    func testUserLiveResizeCancelsPendingDelayedFrameRestoration() {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let coordinator = WindowAccessor.Coordinator()
        let target = CGRect(x: 150, y: 150, width: 800, height: 600)
        let visible = CGRect(x: 0, y: 0, width: 1600, height: 1000)

        WindowAccessor.applyFrameApplications(
            to: window,
            targetFrame: target,
            visibleFrames: [visible],
            fullScreenContextProvider: { _ in false },
            multiTabContextProvider: { _ in false }
        )
        coordinator.monitor(window: window, startupPhase: .restoring(targetFrame: target))

        // Simulate user starting a live resize and choosing a custom frame before the 0.20s/0.80s delayed re-apply.
        let userChosen = CGRect(x: 200, y: 200, width: 520, height: 420)
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window)
        window.setFrame(userChosen, display: false)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)

        // R2-52: Wait past BOTH delayed frame application deadlines (0.20s and 0.80s).
        let waited = expectation(description: "wait past 0.80s delayed frame reapply")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95) { waited.fulfill() }
        wait(for: [waited], timeout: 3)

        XCTAssertEqual(window.frame.width, userChosen.width, accuracy: 1.0,
                       "Delayed frame restore must not overwrite a user-resized window")
        coordinator.stopMonitoring()
    }

    // MARK: - S03, S04, S1-13 & R2-32: Simultaneous multi-writer preference merge & finite font-size validation

    func testSharedPreferenceStoreMergesSimultaneousConcurrentWritersWithoutLosingKeys() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prefs-r2-32-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plist = dir.appendingPathComponent("shared.plist")
        // Seed initial plist so both writers start from the same initial on-disk version.
        let seed = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        seed.set("en", forKey: "uiLanguage")
        XCTAssertTrue(seed.synchronize())

        let writerA = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        let writerB = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        writerA.set("dark", forKey: "preferredAppearanceMode")
        writerB.set(22.0, forKey: "baseFontSize")

        // B12-52: Synchronize both writers with explicit lock-attempt barrier signaling and checked waits!
        let aEnteredLock = expectation(description: "writer A acquired file lock")
        let bAttemptingLock = expectation(description: "writer B reached file lock acquisition")
        let releaseA = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var aStillInsideLock = false
        var bEnteredCriticalSectionWhileAHeldLock = false
        var aWaitResult: DispatchTimeoutResult = .timedOut

        writerA.afterDiskReadBeforeWriteInSynchronize = {
            stateLock.lock(); aStillInsideLock = true; stateLock.unlock()
            aEnteredLock.fulfill()
            aWaitResult = releaseA.wait(timeout: .now() + 5)
            stateLock.lock(); aStillInsideLock = false; stateLock.unlock()
        }
        writerB.beforeLockAcquireInSynchronize = {
            bAttemptingLock.fulfill()
        }
        writerB.beforeDiskReadInSynchronize = {
            stateLock.lock()
            if aStillInsideLock { bEnteredCriticalSectionWhileAHeldLock = true }
            stateLock.unlock()
        }

        let doneA = expectation(description: "writer A done")
        let doneB = expectation(description: "writer B done")
        var okA = false
        var okB = false

        DispatchQueue.global(qos: .userInitiated).async {
            okA = writerA.synchronize()
            doneA.fulfill()
        }
        wait(for: [aEnteredLock], timeout: 3)

        // Start writer B while writer A holds the file lock between read and write.
        DispatchQueue.global(qos: .userInitiated).async {
            okB = writerB.synchronize()
            doneB.fulfill()
        }
        wait(for: [bAttemptingLock], timeout: 3)
        // Confirm A still holds the protected section right as B contends on the lock, then release A!
        stateLock.lock()
        let aHeldWhenBContended = aStillInsideLock
        let overlapDetected = bEnteredCriticalSectionWhileAHeldLock
        stateLock.unlock()
        XCTAssertTrue(aHeldWhenBContended, "Writer A must still occupy the protected section when B attempts lock acquisition")
        XCTAssertFalse(overlapDetected, "Writer B must not enter protected section while Writer A holds lock")
        releaseA.signal()

        wait(for: [doneA, doneB], timeout: 5)
        XCTAssertEqual(aWaitResult, .success, "Writer A barrier wait must succeed without timing out")
        XCTAssertTrue(okA)
        XCTAssertTrue(okB)
        XCTAssertFalse(bEnteredCriticalSectionWhileAHeldLock)

        // A third fresh store MUST observe BOTH writers' keys (neither clobbered!).
        let verify = SharedPreferenceStore(fileURL: plist, alwaysReload: true)
        XCTAssertEqual(verify.string(forKey: "preferredAppearanceMode"), "dark")
        XCTAssertEqual(verify.double(forKey: "baseFontSize"), 22.0)
        XCTAssertEqual(verify.string(forKey: "uiLanguage"), "en")
    }

    func testSharedPreferenceStoreMergesInterleavedExternalEditsWithoutClobbering() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prefs-s03-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plist = dir.appendingPathComponent("shared.plist")
        let storeA = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        let storeB = SharedPreferenceStore(fileURL: plist, alwaysReload: false)

        // Store A sets keyA (pending in memory, not yet synced).
        storeA.set("dark", forKey: "preferredAppearanceMode")
        // Store B writes keyB to disk.
        storeB.set(18.0, forKey: "baseFontSize")
        XCTAssertTrue(storeB.synchronize())

        // Reading from Store A must load Store B's baseFontSize while keeping A's unsynced preferredAppearanceMode!
        XCTAssertEqual(storeA.double(forKey: "baseFontSize"), 18.0)
        XCTAssertEqual(storeA.string(forKey: "preferredAppearanceMode"), "dark")

        // Syncing Store A merges both keys on disk.
        XCTAssertTrue(storeA.synchronize())
        let reader = SharedPreferenceStore(fileURL: plist, alwaysReload: true)
        XCTAssertEqual(reader.string(forKey: "preferredAppearanceMode"), "dark")
        XCTAssertEqual(reader.double(forKey: "baseFontSize"), 18.0)

        // Syncing an unmodified storeC must NOT overwrite disk changes.
        let storeC = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        storeB.set("fr", forKey: "uiLanguage")
        XCTAssertTrue(storeB.synchronize())
        XCTAssertTrue(storeC.synchronize())
        XCTAssertEqual(SharedPreferenceStore(fileURL: plist, alwaysReload: true).string(forKey: "uiLanguage"), "fr")
    }

    func testAppearancePreferenceRejectsNonFiniteAndOutOfRangeFontSizes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prefs-s04-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plist = dir.appendingPathComponent("shared.plist")
        let suite = "PrefsS04.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let shared = SharedPreferenceStore(fileURL: plist, alwaysReload: false)
        let pref = AppearancePreference(sharedStore: shared, localStore: defaults, migrateFromAppGroup: false)

        for bad in [Double.nan, Double.infinity, -Double.infinity, -5.0, 0.0, 1e30] {
            shared.set(bad, forKey: "baseFontSize")
            shared.set(bad, forKey: "finderPaneFontSize")
            XCTAssertEqual(pref.baseFontSize, 14)
            XCTAssertEqual(pref.finderPaneFontSize, 13)
            XCTAssertEqual(Int(pref.baseFontSize), 14)
            XCTAssertEqual(Int(pref.finderPaneFontSize), 13)
        }

        pref.baseFontSize = 20
        XCTAssertEqual(pref.baseFontSize, 20)
    }

    // MARK: - S06: UpdateRestorationManager scoped clearing

    func testUpdateRestorationDoesNotClearNewerOpenedDocumentWhenOldRestoreFails() throws {
        let suite = "UpdateRestoreS06.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ur-s06-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let docA = dir.appendingPathComponent("a.md")
        let docB = dir.appendingPathComponent("b.md")
        try "B".write(to: docB, atomically: true, encoding: .utf8)

        let manager = UpdateRestorationManager(store: defaults)
        manager.saveLastOpenedFile(url: docA)
        manager.markUpdatePending()
        // Trigger restoration of missing docA with a slight delay, then immediately open docB.
        manager.restoreLastOpenedFile(delay: 0.05)
        manager.saveLastOpenedFile(url: docB)

        let waited = expectation(description: "wait past restore delay")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { waited.fulfill() }
        wait(for: [waited], timeout: 2)

        XCTAssertEqual(manager.getLastOpenedFile()?.path, docB.path,
                       "Failed restoration of document A must not erase newly opened document B")
    }

    // MARK: - S08 & S09: External editor failure callback & Finder reveal clipboard safety

    func testExternalEditorReportsNonZeroExitStatus() {
        let done = expectation(description: "non-zero exit triggers failure callback")
        var capturedError: Error?
        DocumentOpenSupport.openInExternalEditor(
            URL(fileURLWithPath: "/nonexistent/file.md"),
            executablePath: "/usr/bin/false",
            arguments: []
        ) { error in
            capturedError = error
            done.fulfill()
        }
        wait(for: [done], timeout: 3)
        XCTAssertNotNil(capturedError)
    }

    func testFinderRevealFolderOpenFailureDoesNotSilentlyOverwriteClipboard() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("finder-s09-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing = dir.appendingPathComponent("gone.md")
        let outcome = DocumentFinderReveal.reveal(missing) { _ in }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("KEEP_USER_CLIPBOARD", forType: .string)

        var followUpTriggered = false
        let presentation = try XCTUnwrap(DocumentFinderReveal.failurePresentation(
            for: outcome,
            originalURL: missing,
            openFolder: { _ in false },
            pasteboard: board,
            onFolderOpenFailure: { _ in followUpTriggered = true }
        ))
        XCTAssertEqual(presentation.guidance, DocumentFinderReveal.finderGuidanceKey)
        presentation.recoveryAction()

        XCTAssertTrue(followUpTriggered)
        XCTAssertEqual(board.string(forType: .string), "KEEP_USER_CLIPBOARD",
                       "Failing to open the containing folder must not silently overwrite the user's clipboard")
    }

    // MARK: - O01, O02, O03, O04: CLI router, probe timestamping, bounded command timeout, exact pluginkit path

    func testCLIArgumentRouterEnforcesMutualExclusionAndDoubleDashTerminator() {
        XCTAssertEqual(CLIArgumentRouter.parse(["FluxMarkdown"]), .gui)
        XCTAssertEqual(CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "a.md"]), .exportPDF(inputPath: "a.md", outputPath: nil))
        XCTAssertEqual(
            CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "--", "--repair-quicklook", "out.pdf"]),
            .exportPDF(inputPath: "--repair-quicklook", outputPath: "out.pdf")
        )
        if case .invalid = CLIArgumentRouter.parse(["FluxMarkdown", "--export-pdf", "a.md", "--repair-quicklook"]) {
            // Expected conflict rejection
        } else {
            XCTFail("Conflicting --export-pdf and --repair-quicklook flags must be rejected")
        }
        if case .invalid = CLIArgumentRouter.parse(["FluxMarkdown", "--default-md-state", "--repair-quicklook"]) {
            // Expected
        } else {
            XCTFail("Multiple modes must be rejected")
        }
    }

    func testQuickLookProbeEvidenceRejectsStaleTimestampFromPriorRun() throws {
        let token = UUID().uuidString
        let executable = URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview")
        let oldTimestamp = "2026-12-21 10:00:00.000000+0800"
        let newTimestamp = "2026-12-21 10:05:00.000000+0800"
        let startDate = ISO8601DateFormatter().date(from: "2026-12-21T10:04:00+08:00")!

        let oldJSON = String(decoding: try JSONSerialization.data(withJSONObject: [[
            "eventMessage": QuickLookProbeEvidence.marker(token: token, version: "1.66.973", build: "973", stage: "rendered"),
            "subsystem": "com.markdownquicklook.app",
            "processImagePath": executable.path,
            "timestamp": oldTimestamp
        ]]), as: UTF8.self)
        let newJSON = String(decoding: try JSONSerialization.data(withJSONObject: [[
            "eventMessage": QuickLookProbeEvidence.marker(token: token, version: "1.66.973", build: "973", stage: "rendered"),
            "subsystem": "com.markdownquicklook.app",
            "processImagePath": executable.path,
            "timestamp": newTimestamp
        ]]), as: UTF8.self)

        XCTAssertFalse(QuickLookProbeEvidence.rendered(in: oldJSON, token: token, version: "1.66.973", build: "973", executableURL: executable, notBefore: startDate))
        XCTAssertTrue(QuickLookProbeEvidence.rendered(in: newJSON, token: token, version: "1.66.973", build: "973", executableURL: executable, notBefore: startDate))
    }

    func testQuickLookRegistrationRunEnforcesTimeoutAndOutputCap() {
        let timedOut = QuickLookRegistration.run("/bin/sleep", ["5"], timeout: 0.2)
        XCTAssertEqual(timedOut.status, -15)

        let capped = QuickLookRegistration.run("/bin/sh", ["-c", "head -c 65536 /dev/zero | tr '\\0' 'A'"], timeout: 5, maxOutputBytes: 1024)
        XCTAssertLessThanOrEqual(capped.output.utf8.count, 1024)
    }

    func testRegistrationSummaryMatchesExactCanonicalPathNotSuffixAcrossVolumes() {
        let expected = URL(fileURLWithPath: "/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex")
        let otherVolumeLine = "+ com.xykong.Markdown.QuickLook(1.0) id date /Volumes/Backup/Applications/FluxMarkdown.app/Contents/PlugIns/MarkdownPreview.appex"
        let summary = QuickLookRegistration.registrationSummary(otherVolumeLine, expectedExtension: expected)
        XCTAssertEqual(summary["registeredCopies"], "1")
        XCTAssertEqual(summary["installedCopyRegistered"], "false")
        XCTAssertEqual(summary["installedCopyEnabled"], "false")
        XCTAssertEqual(summary["otherRegisteredCopies"], "1")
    }
}
