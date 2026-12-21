import XCTest
import AppKit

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
            inspect: { _ in
                inspectedOffMain = !Thread.isMainThread
                enteredInspect.fulfill()
                _ = gate.wait(timeout: .now() + 3)
                return .ready(fileURL)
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

    func testRevealInFinderIsWiredInMenuToolbarAndContextMenu() throws {
        var root = URL(fileURLWithPath: #filePath)
        while root.path != "/" && !FileManager.default.fileExists(atPath: root.appendingPathComponent("project.yml").path) {
            root.deleteLastPathComponent()
        }

        let commandsSource = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/DocumentPathCommands.swift"), encoding: .utf8)
        let appSource = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/MarkdownApp.swift"), encoding: .utf8)
        let webViewSource = try String(contentsOf: root.appendingPathComponent("Sources/Markdown/MarkdownWebView.swift"), encoding: .utf8)

        XCTAssertTrue(commandsSource.contains("Reveal in Finder"))
        XCTAssertTrue(commandsSource.contains(".keyboardShortcut(\"r\", modifiers: [.command, .option])"))
        XCTAssertTrue(commandsSource.contains("DocumentFinderReveal.revealWithFeedback"))

        XCTAssertTrue(appSource.contains("Reveal in Finder (⌥⌘R)"))
        XCTAssertTrue(appSource.contains("DocumentFinderReveal.revealWithFeedback"))

        XCTAssertTrue(webViewSource.contains("Reveal in Finder"))
        XCTAssertTrue(webViewSource.contains("revealInFinderHandler"))
    }
}
