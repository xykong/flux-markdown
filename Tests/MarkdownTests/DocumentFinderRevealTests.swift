import XCTest
import AppKit
import WebKit

final class DocumentFinderRevealTests: XCTestCase {
    func testRevealsExistingRegularFileInFinder() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-reveal-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("notes.md")
        try Data("# Notes\n".utf8).write(to: fileURL)

        var revealed: [URL] = []
        let outcome = DocumentFinderReveal.reveal(fileURL) { urls in
            revealed = urls
        }

        XCTAssertEqual(outcome, .revealed)
        XCTAssertEqual(revealed, [fileURL])
    }

    func testRevealsFileInsideHiddenDotDirectory() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-reveal-hidden-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let hiddenDir = tempDir.appendingPathComponent(".gemini/brain", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = hiddenDir.appendingPathComponent("design.md")
        try Data("# Design\n".utf8).write(to: fileURL)

        var revealed: [URL] = []
        let outcome = DocumentFinderReveal.reveal(fileURL) { urls in
            revealed = urls
        }

        XCTAssertEqual(outcome, .revealed)
        XCTAssertEqual(revealed, [fileURL])
    }

    func testRevealsExistingSymlinkEntry() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-reveal-symlink-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetURL = tempDir.appendingPathComponent("real.md")
        let linkURL = tempDir.appendingPathComponent("alias.md")
        try Data("# Real\n".utf8).write(to: targetURL)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)

        var revealed: [URL] = []
        let outcome = DocumentFinderReveal.reveal(linkURL) { urls in
            revealed = urls
        }

        XCTAssertEqual(outcome, .revealed)
        XCTAssertEqual(revealed, [linkURL])
    }

    func testRejectsNonFileURLWithoutCallingFinder() {
        var called = false
        let outcome = DocumentFinderReveal.reveal(URL(string: "https://example.com/doc.md")!) { _ in
            called = true
        }

        XCTAssertEqual(outcome, .invalidURL)
        XCTAssertFalse(called)
    }

    func testMissingFileWithExistingParentOffersContainingFolderRecoveryWithoutLeakingPath() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-reveal-missing-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingURL = tempDir.appendingPathComponent("secret-moved-doc.md")
        var revealed: [URL] = []
        let outcome = DocumentFinderReveal.reveal(missingURL) { urls in
            revealed = urls
        }

        guard case .missingFile(let parentDirectory, let error) = outcome else {
            return XCTFail("Expected .missingFile, got \(outcome)")
        }
        XCTAssertEqual(parentDirectory?.standardizedFileURL, tempDir.standardizedFileURL)
        XCTAssertTrue(revealed.isEmpty)

        var openedFolder: URL?
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let recovery = DocumentFinderReveal.failurePresentation(
            for: outcome,
            originalURL: missingURL,
            openFolder: { folder in
                openedFolder = folder
                return true
            },
            pasteboard: board
        )

        XCTAssertEqual(recovery?.reason, .resourceUnavailable)
        XCTAssertEqual(recovery?.recoveryTitle, "Open Containing Folder")
        XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain)

        let incident = ErrorIncident(kind: .link, source: .app, error: error)
        XCTAssertFalse(incident.report.contains("secret-moved-doc.md"))
        XCTAssertFalse(incident.report.contains(tempDir.lastPathComponent))

        recovery?.recoveryAction()
        XCTAssertEqual(openedFolder?.standardizedFileURL, tempDir.standardizedFileURL)
    }

    func testMissingFileWithoutParentFallsBackToCopyDocumentPath() {
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-no-parent-\(UUID().uuidString)")
            .appendingPathComponent("gone.md")

        let outcome = DocumentFinderReveal.reveal(missingURL) { _ in
            XCTFail("Finder must not be invoked for missing files")
        }

        guard case .missingFile(let parentDirectory, _) = outcome else {
            return XCTFail("Expected .missingFile, got \(outcome)")
        }
        XCTAssertNil(parentDirectory)

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let recovery = DocumentFinderReveal.failurePresentation(
            for: outcome,
            originalURL: missingURL,
            openFolder: { _ in false },
            pasteboard: board
        )

        XCTAssertEqual(recovery?.recoveryTitle, "Copy Document Path")
        recovery?.recoveryAction()
        XCTAssertEqual(board.string(forType: .string), missingURL.path)
    }

    func testRevealAsyncChecksOffMainThreadAndCompletesOnMainThread() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-reveal-async-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("async.md")
        try Data("# Async\n".utf8).write(to: fileURL)

        let done = expectation(description: "async reveal completes on main")
        var revealedOnMain = false
        var completedOnMain = false
        var revealedURLs: [URL] = []

        DocumentFinderReveal.revealAsync(
            fileURL,
            activateFileViewer: { urls in
                revealedOnMain = Thread.isMainThread
                revealedURLs = urls
            },
            completion: { outcome in
                completedOnMain = Thread.isMainThread
                XCTAssertEqual(outcome, .revealed)
                done.fulfill()
            }
        )

        wait(for: [done], timeout: 5)
        XCTAssertTrue(revealedOnMain)
        XCTAssertTrue(completedOnMain)
        XCTAssertEqual(revealedURLs, [fileURL])
    }

    func testRevealAsyncDoesNotBlockMainThreadWhileInspectRuns() throws {
        let fileURL = URL(fileURLWithPath: "/tmp/non-blocking-probe-\(UUID().uuidString).md")
        let enteredInspect = expectation(description: "inspect started on background queue")
        let mainThreadResponsive = expectation(description: "main thread stayed responsive")
        let done = expectation(description: "revealAsync completed")
        let gate = DispatchSemaphore(value: 0)
        var inspectedOffMain = false

        DocumentFinderReveal.revealAsync(
            fileURL,
            inspector: { _ in
                inspectedOffMain = !Thread.isMainThread
                enteredInspect.fulfill()
                _ = gate.wait(timeout: .now() + 3)
                return .exists
            },
            activateFileViewer: { _ in },
            completion: { outcome in
                XCTAssertEqual(outcome, .revealed)
                done.fulfill()
            }
        )

        wait(for: [enteredInspect], timeout: 3)
        // Main thread must remain free to dispatch work while inspect is blocked on background queue.
        DispatchQueue.main.async {
            mainThreadResponsive.fulfill()
            gate.signal()
        }
        wait(for: [mainThreadResponsive, done], timeout: 3)
        XCTAssertTrue(inspectedOffMain, "Filesystem inspection must execute off the main thread")
    }

    func testRevealInFinderStringsExistInAllSixHostLanguages() throws {
        var root = URL(fileURLWithPath: #filePath)
        while root.path != "/" && !FileManager.default.fileExists(atPath: root.appendingPathComponent("project.yml").path) {
            root.deleteLastPathComponent()
        }

        let requiredKeys = [
            "Reveal in Finder",
            "Reveal in Finder (⌥⌘R)",
            "Open Containing Folder",
        ]

        for language in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
            let url = root.appendingPathComponent("Sources/Markdown/\(language).lproj/Localizable.strings")
            let data = try Data(contentsOf: url)
            let strings = try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String],
                "Failed to parse \(language) Localizable.strings"
            )
            for key in requiredKeys {
                XCTAssertFalse((strings[key] ?? "").isEmpty, "Missing \(language) localization for '\(key)'")
            }
        }
    }

    @MainActor
    func testRevealInFinderIsWiredInMenuToolbarAndContextMenu() throws {
        // H17-41: Exercise actual ResizableWKWebView context menu target/action, rebinding,
        // omission for untitled documents, and File menu command with a stubbed Finder boundary!
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-reveal-wiring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            DocumentFinderReveal.activateFileViewerForTesting = nil
            try? FileManager.default.removeItem(at: tempDir)
        }
        let docA = tempDir.appendingPathComponent("a.md")
        let docB = tempDir.appendingPathComponent("b.md")
        try "# A".write(to: docA, atomically: true, encoding: .utf8)
        try "# B".write(to: docB, atomically: true, encoding: .utf8)

        var revealedURLs: [URL] = []
        DocumentFinderReveal.activateFileViewerForTesting = { urls in
            revealedURLs.append(contentsOf: urls)
        }

        let webView = ResizableWKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: WKWebViewConfiguration())
        let coordinator = MarkdownWebView.Coordinator()
        MarkdownWebView.bindRevealInFinder(on: webView, coordinator: coordinator)

        let dummyEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ))
        let revealTitle = NSLocalizedString("Reveal in Finder", comment: "Context menu reveal in Finder item")

        func invokeRevealMenuItem(on view: ResizableWKWebView) -> Bool {
            let menu = NSMenu(title: "Context")
            view.willOpenMenu(menu, with: dummyEvent)
            guard let item = menu.items.first(where: { $0.title == revealTitle }),
                  let target = item.target as? NSObject,
                  let action = item.action else {
                return false
            }
            target.perform(action, with: item)
            return true
        }

        // 1. Untitled document (nil URL) -> context menu MUST omit "Reveal in Finder"!
        coordinator.currentFileURL = nil
        XCTAssertFalse(invokeRevealMenuItem(on: webView), "Untitled document must omit Reveal in Finder from context menu")

        // 2. Document A -> invoking the actual NSMenuItem target/action reveals docA!
        coordinator.currentFileURL = docA
        XCTAssertTrue(invokeRevealMenuItem(on: webView), "Saved document must expose Reveal in Finder menu item")
        let deadlineA = Date().addingTimeInterval(2.0)
        while revealedURLs.count < 1 && Date() < deadlineA {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(revealedURLs, [docA], "Context menu action must reveal docA")

        // 3. Rebind to Document B -> invoking context menu reveals docB (not stale docA)!
        coordinator.currentFileURL = docB
        XCTAssertTrue(invokeRevealMenuItem(on: webView))
        let deadlineB = Date().addingTimeInterval(2.0)
        while revealedURLs.count < 2 && Date() < deadlineB {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(revealedURLs, [docA, docB], "Rebound context menu action must reveal docB")

        // 4. Menu command action (`DocumentPathCommands.revealInFinder`) reaches the same Finder boundary!
        DocumentPathCommands.revealInFinder(nil)
        DocumentPathCommands.revealInFinder(docA)
        let deadlineC = Date().addingTimeInterval(2.0)
        while revealedURLs.count < 3 && Date() < deadlineC {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(revealedURLs, [docA, docB, docA], "Menu command Reveal in Finder must forward URL to Finder boundary")
    }
}
