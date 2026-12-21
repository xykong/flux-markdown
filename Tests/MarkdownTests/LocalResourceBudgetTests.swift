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

        // Cancel deterministically while read is in flight, then unblock reader, wait for background queue barrier, and drain main queue.
        handler.webView(webView, stop: task)
        releaseRead.signal()
        wait(for: [readCompleted], timeout: 2)
        handler.waitForResourceQueueForTesting()

        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)

        XCTAssertTrue(sawCancelled, "Background read must observe cancellation immediately")
        XCTAssertEqual(task.callbacks, 0, "Stopped WKURLSchemeTask must receive zero callbacks")
    }

    func testInFlightReservationsEnforceAggregateBudgetAndDeduplicateConcurrentReads() throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let img1 = directory.appendingPathComponent("a.png")
        let img2 = directory.appendingPathComponent("b.png")
        let payload = Data(repeating: 0x5A, count: 600)
        try payload.write(to: img1)
        try payload.write(to: img2)

        let doc = directory.appendingPathComponent("doc.md")
        let analysis = MarkdownImageDataCollector.analyze(
            from: doc,
            content: "![a](a.png)\n![b](b.png)",
            limits: .init(maxImageCount: 4, maxImageBytes: 1000, maxTotalBytes: 2000),
            includeInlinePayload: false
        )
        let handler = LocalSchemeHandler()
        // Total budget 1000 bytes: img1 (600) fits, duplicate read of img1 shares ONE read, img2 (600) exceeds reserved+committed 1000!
        handler.limits = .init(maxImageCount: 4, maxImageBytes: 1000, maxTotalBytes: 1000)
        handler.setAuthorizedResources(analysis.authorizedResources, baseDirectory: analysis.canonicalBaseDirectory)

        var readCalls = 0
        let entered = expectation(description: "first read entered")
        let release = DispatchSemaphore(value: 0)
        handler.readResourceOverride = { resource, maxBytes, isCancelled in
            readCalls += 1
            if readCalls == 1 {
                entered.fulfill()
                release.wait()
            }
            return try resource.readBounded(maxBytes: maxBytes, shouldCancel: isCancelled)
        }

        let webView = WKWebView()
        let t1 = ImageTask(URL(string: "local-md://\(img1.path)")!)
        let t1Dup = ImageTask(URL(string: "local-md://\(img1.path)")!)
        let t2 = ImageTask(URL(string: "local-md://\(img2.path)")!)
        let d1 = expectation(description: "t1 done")
        let d1Dup = expectation(description: "t1Dup done")
        let d2 = expectation(description: "t2 rejected")
        t1.finished = { d1.fulfill() }
        t1Dup.finished = { d1Dup.fulfill() }
        t2.finished = { d2.fulfill() }

        handler.webView(webView, start: t1)
        wait(for: [entered], timeout: 2)
        // While t1 is in flight, duplicate read shares the reservation and t2 is rejected BEFORE allocating.
        handler.webView(webView, start: t1Dup)
        handler.webView(webView, start: t2)
        wait(for: [d2], timeout: 2)
        XCTAssertNotNil(t2.error, "Second image exceeding reserved aggregate budget must be rejected before reading")

        release.signal()
        wait(for: [d1, d1Dup], timeout: 2)
        XCTAssertEqual(readCalls, 1, "Concurrent duplicate requests for the same path must deduplicate into one read")
        XCTAssertEqual(t1.receivedData, payload)
        XCTAssertEqual(t1Dup.receivedData, payload)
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
