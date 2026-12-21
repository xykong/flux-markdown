import XCTest

final class LocalSchemeHandlerTests: XCTestCase {

    func testResolveFilePathStripsQueryParameters() {
        let handler = LocalSchemeHandler()
        let url = URL(string: "local-md:///Users/me/docs/image.png?v=42")!
        let resolved = handler.resolveFilePath(from: url)
        XCTAssertEqual(resolved, "/Users/me/docs/image.png")
    }

    func testResolveFilePathPreservesPathWithoutQuery() {
        let handler = LocalSchemeHandler()
        let url = URL(string: "local-md:///Users/me/docs/image.png")!
        let resolved = handler.resolveFilePath(from: url)
        XCTAssertEqual(resolved, "/Users/me/docs/image.png")
    }

    func testResolveFilePathHandlesHostBasedURL() {
        let handler = LocalSchemeHandler()
        let url = URL(string: "local-md://Users/me/docs/image.png?v=1")!
        let resolved = handler.resolveFilePath(from: url)
        XCTAssertEqual(resolved, "/Users/me/docs/image.png")
    }

    func testResolveContainedFileURLAllowsExplicitImageInsideBaseDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imageURL = assets.appendingPathComponent("image.png")
        try Data([0x89, 0x50]).write(to: imageURL)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = root
        handler.allowedFileURLs = [imageURL]

        let url = URL(string: "local-md://\(imageURL.path)")!
        let resolved = try XCTUnwrap(handler.resolveContainedFileURL(from: url))
        XCTAssertEqual(resolved.standardizedFileURL.path, imageURL.standardizedFileURL.path)
    }

    func testResolveContainedFileURLRejectsParentDirectoryTraversal() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let handler = LocalSchemeHandler()
        handler.baseDirectory = notes

        let url = URL(string: "local-md://\(notes.path)/../secret.png")!
        XCTAssertNil(handler.resolveContainedFileURL(from: url))
    }

    func testResolveContainedFileURLAllowsExplicitlyReferencedParentImageOnly() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let referencedImage = assets.appendingPathComponent("referenced.png")
        let unreferencedImage = assets.appendingPathComponent("unreferenced.png")
        try Data([0x89, 0x50]).write(to: referencedImage)
        try Data([0x89, 0x50]).write(to: unreferencedImage)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = notes
        handler.allowedFileURLs = Set([referencedImage])

        let referencedURL = URL(string: "local-md://\(referencedImage.path)")!
        let unreferencedURL = URL(string: "local-md://\(unreferencedImage.path)")!

        XCTAssertEqual(
            handler.resolveContainedFileURL(from: referencedURL)?.standardizedFileURL,
            referencedImage.standardizedFileURL
        )
        XCTAssertNil(handler.resolveContainedFileURL(from: unreferencedURL))
    }

    func testResolveContainedFileURLRejectsEncodedParentDirectoryTraversal() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let handler = LocalSchemeHandler()
        handler.baseDirectory = notes

        let url = URL(string: "local-md://\(notes.path)/%2e%2e/secret.png")!
        XCTAssertNil(handler.resolveContainedFileURL(from: url))
    }

    func testResolveContainedFileURLRejectsSymlinkEscape() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let insideImage = notes.appendingPathComponent("inside.png")
        let outsideImage = outside.appendingPathComponent("secret.png")
        try Data([0x89, 0x50]).write(to: insideImage)
        try Data([0x89, 0x50]).write(to: outsideImage)
        // Test BOTH distinct leaf name AND identical leaf name symlinks through the production analyze + setAuthorizedResources path.
        let distinctLink = notes.appendingPathComponent("linked.png")
        let sameNameLink = notes.appendingPathComponent("secret.png")
        try FileManager.default.createSymbolicLink(at: distinctLink, withDestinationURL: outsideImage)
        try FileManager.default.createSymbolicLink(at: sameNameLink, withDestinationURL: outsideImage)

        let docURL = notes.appendingPathComponent("doc.md")
        let analysis = MarkdownImageDataCollector.analyze(
            from: docURL,
            content: "![ok](inside.png)\n![a](linked.png)\n![b](secret.png)",
            includeInlinePayload: false
        )
        XCTAssertEqual(analysis.authorizedResources.map(\.canonicalURL), [insideImage.standardizedFileURL])

        let handler = LocalSchemeHandler()
        handler.setAuthorizedResources(
            analysis.authorizedResources,
            baseDirectory: analysis.canonicalBaseDirectory,
            prefixAliases: analysis.prefixAliases
        )

        // Positive control: legitimate inside image resolves cleanly.
        let validURL = URL(string: "local-md://\(insideImage.path)")!
        XCTAssertEqual(
            handler.resolveContainedFileURL(from: validURL)?.standardizedFileURL,
            insideImage.standardizedFileURL
        )

        // Both symlink escapes (different and matching leaf names) are rejected.
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(notes.path)/linked.png")!))
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(notes.path)/secret.png")!))
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(outsideImage.path)")!))
    }

    func testBuildResponseIncludesCacheControlHeader() {
        let handler = LocalSchemeHandler()
        let url = URL(string: "local-md:///Users/me/docs/image.png?v=42")!
        let data = Data([0x89, 0x50, 0x4E, 0x47])
        let response = handler.buildResponse(for: url, data: data)

        guard let httpResponse = response as? HTTPURLResponse else {
            XCTFail("Expected HTTPURLResponse")
            return
        }

        XCTAssertEqual(httpResponse.value(forHTTPHeaderField: "Cache-Control"), "no-cache, no-store, must-revalidate")
    }

    func testBuildResponseSetsMimeType() {
        let handler = LocalSchemeHandler()
        let pngURL = URL(string: "local-md:///image.png")!
        let jpgURL = URL(string: "local-md:///photo.jpg")!
        let svgURL = URL(string: "local-md:///icon.svg")!
        let heicURL = URL(string: "local-md:///photo.heic")!
        let avifURL = URL(string: "local-md:///modern.avif")!
        let bmpURL = URL(string: "local-md:///legacy.bmp")!

        let pngResp = handler.buildResponse(for: pngURL, data: Data()) as? HTTPURLResponse
        let jpgResp = handler.buildResponse(for: jpgURL, data: Data()) as? HTTPURLResponse
        let svgResp = handler.buildResponse(for: svgURL, data: Data()) as? HTTPURLResponse
        let heicResp = handler.buildResponse(for: heicURL, data: Data()) as? HTTPURLResponse
        let avifResp = handler.buildResponse(for: avifURL, data: Data()) as? HTTPURLResponse
        let bmpResp = handler.buildResponse(for: bmpURL, data: Data()) as? HTTPURLResponse

        XCTAssertEqual(pngResp?.mimeType, "image/png")
        XCTAssertEqual(jpgResp?.mimeType, "image/jpeg")
        XCTAssertEqual(svgResp?.mimeType, "image/svg+xml")
        XCTAssertEqual(heicResp?.mimeType, "image/heic")
        XCTAssertEqual(avifResp?.mimeType, "image/avif")
        XCTAssertEqual(bmpResp?.mimeType, "image/bmp")
    }

    func testResolveFilePathHandlesPercentEncodedHashPercentAndQuery() {
        let handler = LocalSchemeHandler()
        let url = URL(string: "local-md:///Users/me/C%23%20100%25%20notes/screenshot%20%231.png?v=7#frag")!
        XCTAssertEqual(handler.resolveFilePath(from: url), "/Users/me/C# 100% notes/screenshot #1.png")
    }

    func testAllowedFileURLsCanonicalizesSymlinkedAncestorDirectories() throws {
        let rawTmp = URL(fileURLWithPath: "/tmp/flux-scheme-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawTmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rawTmp) }

        let image = rawTmp.appendingPathComponent("pic.heic")
        try Data([1, 2, 3]).write(to: image)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = rawTmp
        handler.allowedFileURLs = [image]

        let resolved = handler.resolveContainedFileURL(from: URL(string: "local-md://\(image.path)?v=1")!)
        XCTAssertNotNil(resolved, "allowedFileURLs setter must canonicalize symlinks to match isExplicitlyAllowed")
    }
}

extension LocalSchemeHandlerTests {
    func testLocalSchemeDoesNotServeScriptsOrArbitraryDocuments() {
        let handler = LocalSchemeHandler()
        handler.baseDirectory = URL(fileURLWithPath: "/tmp/docs")
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md:///tmp/docs/secrets.txt")!))
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md:///tmp/docs/script.js")!))
    }
    func testBridgeOnlyAcceptsMainRendererFrame() {
        let bundle = RendererBundleSchemeHandler.rendererURL()
        XCTAssertTrue(RendererBridgePolicy.accepts(url: bundle, isMainFrame: true))
        XCTAssertFalse(RendererBridgePolicy.accepts(url: bundle, isMainFrame: false))
        XCTAssertFalse(RendererBridgePolicy.accepts(url: URL(string: "https://example.org"), isMainFrame: true))
        XCTAssertFalse(RendererBridgePolicy.accepts(url: URL(string: "local-md:///tmp/a.svg"), isMainFrame: true))
    }
}
