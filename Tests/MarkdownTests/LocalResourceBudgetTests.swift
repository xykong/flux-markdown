import XCTest
import WebKit

private final class ImageTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var callbacks = 0
    var receivedData = Data()
    var error: Error?
    var finished: (() -> Void)?
    init(_ url: URL) { request = URLRequest(url: url) }
    func didReceive(_ response: URLResponse) { callbacks += 1 }
    func didReceive(_ data: Data) { receivedData.append(data); callbacks += 1 }
    func didFinish() { callbacks += 1; finished?() }
    func didFailWithError(_ error: Error) { self.error = error; callbacks += 1; finished?() }
}

final class LocalResourceBudgetTests: XCTestCase {
    func testCancelledTaskReceivesNoCallbacksDeterministically() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("image.png")
        try Data([1, 2, 3, 4]).write(to: image)

        let enteredRead = expectation(description: "resourceQueue entered read")
        let readCompleted = expectation(description: "resourceQueue completed read check")
        let releaseRead = DispatchSemaphore(value: 0)
        var sawCancelled = false

        let handler = LocalSchemeHandler()
        handler.baseDirectory = directory
        handler.allowedFileURLs = [image]
        handler.readResourceOverride = { resource, maxBytes, isCancelled in
            enteredRead.fulfill()
            releaseRead.wait()
            sawCancelled = isCancelled()
            readCompleted.fulfill()
            if sawCancelled { throw CocoaError(.userCancelled) }
            return try resource.readBounded(maxBytes: maxBytes, shouldCancel: isCancelled)
        }

        let task = ImageTask(URL(string: "local-md://\(image.path)")!)
        let webView = WKWebView()
        handler.webView(webView, start: task)
        wait(for: [enteredRead], timeout: 2)

        // Cancel deterministically while read is in flight, then unblock reader, wait for background exit, and drain main queue.
        handler.webView(webView, stop: task)
        releaseRead.signal()
        wait(for: [readCompleted], timeout: 2)

        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)

        XCTAssertTrue(sawCancelled, "Background read must observe cancellation immediately")
        XCTAssertEqual(task.callbacks, 0, "Stopped WKURLSchemeTask must receive zero callbacks")
    }

    func testOversizedSchemeReadFails() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("image.png")
        try Data(repeating: 0, count: 8 * 1024 * 1024 + 1).write(to: image)
        let handler = LocalSchemeHandler()
        handler.baseDirectory = directory
        handler.allowedFileURLs = [image]
        let task = ImageTask(URL(string: "local-md://\(image.path)")!)
        let failed = expectation(description: "rejected")
        task.finished = { failed.fulfill() }
        handler.webView(WKWebView(), start: task)
        wait(for: [failed], timeout: 2)
        XCTAssertNotNil(task.error)
        XCTAssertEqual(task.callbacks, 1)
    }

    func testFileSwappedToSymlinkOrDifferentInodeAfterAuthorizationIsRejected() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let docs = root.appendingPathComponent("docs")
        let sub = docs.appendingPathComponent("sub")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let target = sub.appendingPathComponent("pic.png")
        let secret = outside.appendingPathComponent("secret.png")
        try Data([0xAA, 0xBB]).write(to: target)
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: secret)

        let docURL = docs.appendingPathComponent("note.md")
        let analysis = MarkdownImageDataCollector.analyze(from: docURL, content: "![pic](sub/pic.png)")
        XCTAssertEqual(analysis.authorizedResources.count, 1)

        let handler = LocalSchemeHandler()
        handler.setAuthorizedResources(analysis.authorizedResources, baseDirectory: analysis.canonicalBaseDirectory)

        // Positive control: original file succeeds.
        let okTask = ImageTask(URL(string: "local-md://\(target.path)")!)
        let okDone = expectation(description: "original read succeeds")
        okTask.finished = { okDone.fulfill() }
        handler.webView(WKWebView(), start: okTask)
        wait(for: [okDone], timeout: 2)
        XCTAssertNil(okTask.error)
        XCTAssertEqual(okTask.receivedData, Data([0xAA, 0xBB]))

        // Replace intermediate directory `sub` with a symlink to `outside` (TOCTOU swap).
        try FileManager.default.removeItem(at: sub)
        try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: outside)
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: outside.appendingPathComponent("pic.png"))

        let attackTask = ImageTask(URL(string: "local-md://\(target.path)")!)
        let attackDone = expectation(description: "swapped directory symlink rejected")
        attackTask.finished = { attackDone.fulfill() }
        handler.webView(WKWebView(), start: attackTask)
        wait(for: [attackDone], timeout: 2)
        XCTAssertNotNil(attackTask.error, "Directory symlink swap after authorization must be rejected by openat O_NOFOLLOW")
        XCTAssertTrue(attackTask.receivedData.isEmpty)
    }

    func testInvalidateResourcesPreventsStaleDocumentReads() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("a.png")
        try Data([1, 2, 3]).write(to: image)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = directory
        handler.allowedFileURLs = [image]
        XCTAssertNotNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(image.path)")!))

        handler.invalidateResources()
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(image.path)")!))
    }
}
