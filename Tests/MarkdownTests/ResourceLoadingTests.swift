import XCTest

final class ResourceLoadingTests: XCTestCase {
    func testResourceLoaderResolvesWebRendererAndDistSubdirectories() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-resource-loader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // 1. Empty bundle returns nil
        let emptyBundleURL = tempRoot.appendingPathComponent("Empty.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyBundleURL, withIntermediateDirectories: true)
        let emptyBundle = try XCTUnwrap(Bundle(url: emptyBundleURL))
        XCTAssertNil(ResourceLoader.findIndexHtml(in: emptyBundle))

        // 2. dist/index.html is located when present
        let distBundleURL = tempRoot.appendingPathComponent("Dist.bundle", isDirectory: true)
        let distDir = distBundleURL.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: distDir, withIntermediateDirectories: true)
        let distIndex = distDir.appendingPathComponent("index.html")
        try "<!doctype html><script type=\"module\" src=\"./assets/index.js\"></script>".write(
            to: distIndex, atomically: true, encoding: .utf8
        )
        let distBundle = try XCTUnwrap(Bundle(url: distBundleURL))
        let foundDist = try XCTUnwrap(ResourceLoader.findIndexHtml(in: distBundle))
        XCTAssertEqual(foundDist.standardizedFileURL, distIndex.standardizedFileURL)

        // 3. WebRenderer/index.html takes precedence over dist/index.html (use distinct bundle URL to avoid CFBundle cache)
        let precedenceBundleURL = tempRoot.appendingPathComponent("Precedence.bundle", isDirectory: true)
        let precDistDir = precedenceBundleURL.appendingPathComponent("dist", isDirectory: true)
        let precWRDir = precedenceBundleURL.appendingPathComponent("WebRenderer", isDirectory: true)
        try FileManager.default.createDirectory(at: precDistDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: precWRDir, withIntermediateDirectories: true)
        try "<!doctype html><script type=\"module\" src=\"./assets/dist.js\"></script>".write(
            to: precDistDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8
        )
        let wrIndex = precWRDir.appendingPathComponent("index.html")
        try "<!doctype html><script type=\"module\" src=\"./assets/entry.js\"></script>".write(
            to: wrIndex, atomically: true, encoding: .utf8
        )
        let precedenceBundle = try XCTUnwrap(Bundle(url: precedenceBundleURL))
        let foundWR = try XCTUnwrap(ResourceLoader.findIndexHtml(in: precedenceBundle))
        XCTAssertEqual(foundWR.standardizedFileURL, wrIndex.standardizedFileURL)
    }

    func testBuiltRendererEntryExistsAndLoadsModuleScript() throws {
        let projectRoot = URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let distIndex = projectRoot.appendingPathComponent("web-renderer/dist/index.html")
        guard FileManager.default.fileExists(atPath: distIndex.path) else {
            throw XCTSkip("web-renderer/dist/index.html has not been built yet")
        }
        let html = try String(contentsOf: distIndex, encoding: .utf8)
        XCTAssertTrue(html.contains("<script type=\"module\""), "Built index.html must load its module entry script")
        XCTAssertTrue(html.contains("markdown-preview"), "Built index.html must declare the #markdown-preview root")
    }
}
