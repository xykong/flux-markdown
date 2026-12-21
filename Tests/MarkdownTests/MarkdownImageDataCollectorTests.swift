import XCTest

final class MarkdownImageDataCollectorTests: XCTestCase {

    func testAbsoluteImagesAreLimitedToDocumentAndChosenFolders() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let noteFolder = root.appendingPathComponent("notes")
        let chosen = root.appendingPathComponent("assets")
        let other = root.appendingPathComponent("assets-other")
        for folder in [noteFolder, chosen, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let note = noteFolder.appendingPathComponent("note.md")
        let inside = noteFolder.appendingPathComponent("one.png")
        let external = chosen.appendingPathComponent("two images.png")
        let outside = other.appendingPathComponent("three.png")
        let extra = chosen.appendingPathComponent("extra.png")
        for image in [inside, external, outside, extra] { try Data([1]).write(to: image) }
        let link = chosen.appendingPathComponent("linked.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let markdown = [inside, external, outside, link].map { "![image](<\($0.path)>)" }.joined(separator: "\n")
        func images(in folders: [URL]) -> Set<URL> {
            MarkdownImageDataCollector.referencedLocalImageURLs(from: note, content: markdown, absoluteImageFolders: folders)
        }
        XCTAssertEqual(images(in: []), [])
        XCTAssertEqual(images(in: [noteFolder]), [inside])
        XCTAssertEqual(images(in: [noteFolder, chosen]), [inside, external])
    }

    func testRepeatedAliasMissingUnreadableAndInvalidImagePartitions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("pixel.png")
        let invalid = root.appendingPathComponent("invalid.png")
        let unreadable = root.appendingPathComponent("unreadable.png")
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg=="))
        try png.write(to: image)
        try Data("invalid image bytes".utf8).write(to: invalid)
        try png.write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path) }
        let markdown = "![a](pixel.png)\n![repeat](pixel.png)\n![alias](./pixel.png)\n![alias2](folder/../pixel.png)\n![missing](missing.png)\n![invalid](invalid.png)\n![unreadable](unreadable.png)"
        let document = root.appendingPathComponent("test.md")
        let urls = MarkdownImageDataCollector.referencedLocalImageURLs(from: document, content: markdown)
        XCTAssertEqual(urls, Set([image, invalid, unreadable]), "Aliases share the resource URL; metadata alone does not validate decoding/read access")
        let data = MarkdownImageDataCollector.collectImageData(from: document, content: markdown)
        XCTAssertEqual(data["pixel.png"], data["./pixel.png"])
        XCTAssertEqual(data["pixel.png"], data["folder/../pixel.png"])
        XCTAssertNil(data["missing.png"])
        XCTAssertNil(data["unreadable.png"])
        XCTAssertNotNil(data["invalid.png"], "Collector validates bytes/budget; image decoding must be tested in WebKit separately")
    }

    func testThirtyOneThirtyTwoThirtyThreeDistinctImageBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg=="))
        for index in 1...33 { try png.write(to: root.appendingPathComponent("image-\(index).png")) }
        for count in [31, 32, 33] {
            let markdown = (1...count).map { "![Image \($0)](image-\($0).png)" }.joined(separator: "\n")
            let document = root.appendingPathComponent("images.md")
            let data = MarkdownImageDataCollector.collectImageData(from: document, content: markdown)
            let urls = MarkdownImageDataCollector.referencedLocalImageURLs(from: document, content: markdown)
            XCTAssertEqual(urls.count, min(count, 32))
            for index in 1...count {
                let name = "image-\(index).png"
                if index <= 32 {
                    XCTAssertNotNil(data[name])
                    XCTAssertTrue(urls.contains(root.appendingPathComponent(name).standardizedFileURL))
                } else {
                    XCTAssertNil(data[name], "The 33rd distinct resource must remain outside the budget")
                    XCTAssertFalse(urls.contains(root.appendingPathComponent(name).standardizedFileURL))
                }
            }
        }
    }

    func testSVGOnlyCollectionLeavesRasterImagesOnTheLocalScheme() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100%\" viewBox=\"0 0 586.5 1088\"><text>A</text></svg>"
        try Data(svg.utf8).write(to: root.appendingPathComponent("diagram.svg"))
        try Data([0x89,0x50,0x4e,0x47]).write(to: root.appendingPathComponent("image.png"))
        let images = MarkdownImageDataCollector.collectImageData(
            from: root.appendingPathComponent("test.md"),
            content: "![A](diagram.svg)\n![B](image.png)", fileExtensions: ["svg"])
        XCTAssertNotNil(images["diagram.svg"])
        XCTAssertNil(images["image.png"])
        XCTAssertEqual(images.count, 2, "Only the SVG and its ./ alias are included")
    }

    func testCollectsRelativeMarkdownImageAsDataURL() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imageURL = assets.appendingPathComponent("red.svg")
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\"><text>LOCAL IMAGE OK</text></svg>"
        try svg.data(using: .utf8)!.write(to: imageURL)

        let markdownURL = root.appendingPathComponent("note.md")
        let markdown = "![Local relative SVG](assets/red.svg)"
        try markdown.write(to: markdownURL, atomically: true, encoding: .utf8)

        let imageData = MarkdownImageDataCollector.collectImageData(
            from: markdownURL,
            content: markdown
        )

        let dataURL = try XCTUnwrap(imageData["assets/red.svg"])
        XCTAssertTrue(dataURL.hasPrefix("data:image/svg+xml;base64,"))

        let encoded = String(dataURL.dropFirst("data:image/svg+xml;base64,".count))
        let decoded = try XCTUnwrap(Data(base64Encoded: encoded))
        XCTAssertEqual(String(data: decoded, encoding: .utf8), svg)
    }

    func testCollectsParentDirectoryHTMLImageAsDataURL() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let requirements = root.appendingPathComponent("requirements", isDirectory: true)
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: requirements, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imageURL = assets.appendingPathComponent("avatar.png")
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        try png.write(to: imageURL)

        let markdownURL = requirements.appendingPathComponent("avatars.md")
        let source = "../assets/avatar.png"
        let markdown = #"<img src="../assets/avatar.png" width="160" alt="Avatar">"#

        let imageData = MarkdownImageDataCollector.collectImageData(
            from: markdownURL,
            content: markdown
        )

        let dataURL = try XCTUnwrap(imageData[source])
        XCTAssertTrue(dataURL.hasPrefix("data:image/png;base64,"))
    }

    func testExtractsOnlyExplicitLocalImageReferences() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let requirements = root.appendingPathComponent("requirements", isDirectory: true)
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: requirements, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let referencedURL = assets.appendingPathComponent("referenced.png")
        let unreferencedURL = assets.appendingPathComponent("unreferenced.png")
        try Data([0x89, 0x50]).write(to: referencedURL)
        try Data([0x89, 0x50]).write(to: unreferencedURL)

        let markdownURL = requirements.appendingPathComponent("avatars.md")
        let markdown = """
        <img src='../assets/referenced.png' alt='Referenced'>
        <img src="https://example.com/network.png" alt="Network">
        """

        let references = MarkdownImageDataCollector.referencedLocalImageURLs(
            from: markdownURL,
            content: markdown
        )

        XCTAssertEqual(references, Set([referencedURL.resolvingSymlinksInPath().standardizedFileURL]))
        XCTAssertFalse(references.contains(unreferencedURL.resolvingSymlinksInPath().standardizedFileURL))
    }

    func testSkipsNetworkEmbeddedAndAbsoluteImageReferences() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let markdownURL = root.appendingPathComponent("note.md")
        let markdown = """
        ![Network](https://example.com/image.png)
        ![Embedded](data:image/png;base64,abc)
        ![Absolute](/Users/me/image.png)
        ![File](file:///Users/me/image.png)
        """

        let imageData = MarkdownImageDataCollector.collectImageData(
            from: markdownURL,
            content: markdown
        )

        XCTAssertTrue(imageData.isEmpty)
    }

    func testSkipsUnknownFileTypes() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try "unknown".write(
            to: notes.appendingPathComponent("data.txt"),
            atomically: true,
            encoding: .utf8
        )

        let markdownURL = notes.appendingPathComponent("note.md")
        let markdown = """
        ![Unknown](data.txt)
        """

        let imageData = MarkdownImageDataCollector.collectImageData(
            from: markdownURL,
            content: markdown
        )

        XCTAssertTrue(imageData.isEmpty)
    }

    func testSkipsSymlinkedImageReference() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let outsideImage = outside.appendingPathComponent("secret.png")
        try Data([0x89, 0x50]).write(to: outsideImage)
        try FileManager.default.createSymbolicLink(
            at: notes.appendingPathComponent("linked.png"),
            withDestinationURL: outsideImage
        )

        let markdownURL = notes.appendingPathComponent("note.md")
        let markdown = "![Linked](linked.png)"

        let imageData = MarkdownImageDataCollector.collectImageData(
            from: markdownURL,
            content: markdown
        )
        let references = MarkdownImageDataCollector.referencedLocalImageURLs(
            from: markdownURL,
            content: markdown
        )

        XCTAssertTrue(imageData.isEmpty)
        XCTAssertTrue(references.isEmpty)
    }

    func testSkipsImagesLargerThanPerImageLimit() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imageURL = root.appendingPathComponent("large.png")
        try Data(repeating: 0xAB, count: 9).write(to: imageURL)

        let markdownURL = root.appendingPathComponent("note.md")
        let markdown = "![Large](large.png)"

        let imageData = MarkdownImageDataCollector.collectImageData(
            from: markdownURL,
            content: markdown,
            limits: MarkdownImageDataCollector.Limits(
                maxImageCount: 10,
                maxImageBytes: 8,
                maxTotalBytes: 100
            )
        )

        XCTAssertTrue(imageData.isEmpty)
    }

    func testStopsBeforeExceedingImageCountLimit() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data([1]).write(to: root.appendingPathComponent("one.png"))
        try Data([2]).write(to: root.appendingPathComponent("two.png"))

        let markdownURL = root.appendingPathComponent("note.md")
        let markdown = """
        ![One](one.png)
        ![Two](two.png)
        """

        let imageData = MarkdownImageDataCollector.collectImageData(
            from: markdownURL,
            content: markdown,
            limits: MarkdownImageDataCollector.Limits(
                maxImageCount: 1,
                maxImageBytes: 8,
                maxTotalBytes: 100
            )
        )

        XCTAssertNotNil(imageData["one.png"])
        XCTAssertNil(imageData["two.png"])
    }

    func testSkipsImagesThatWouldExceedTotalByteLimit() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data(repeating: 0x01, count: 5).write(to: root.appendingPathComponent("one.png"))
        try Data(repeating: 0x02, count: 5).write(to: root.appendingPathComponent("two.png"))

        let markdownURL = root.appendingPathComponent("note.md")
        let markdown = """
        ![One](one.png)
        ![Two](two.png)
        """

        let imageData = MarkdownImageDataCollector.collectImageData(
            from: markdownURL,
            content: markdown,
            limits: MarkdownImageDataCollector.Limits(
                maxImageCount: 10,
                maxImageBytes: 8,
                maxTotalBytes: 8
            )
        )

        XCTAssertNotNil(imageData["one.png"])
        XCTAssertNil(imageData["two.png"])
    }

    func testSkipsImageLargerThanTotalLimitEvenWhenPerImageLimitAllowsIt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data(repeating: 0x01, count: 9).write(to: root.appendingPathComponent("too-large.png"))

        let markdownURL = root.appendingPathComponent("note.md")
        let markdown = "![TooLarge](too-large.png)"

        let imageData = MarkdownImageDataCollector.collectImageData(
            from: markdownURL,
            content: markdown,
            limits: MarkdownImageDataCollector.Limits(
                maxImageCount: 10,
                maxImageBytes: 100,
                maxTotalBytes: 8
            )
        )

        XCTAssertTrue(imageData.isEmpty)
    }
}

extension MarkdownImageDataCollectorTests {
    func testReferenceImagesAndParenthesizedNamesShareResourceBudget() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appendingPathComponent("photo (1).png")
        try Data([1, 2, 3]).write(to: image)
        let markdown = "![one][pic]\n![two](<photo (1).png>)\n\n[pic]: <photo (1).png>"
        let document = root.appendingPathComponent("test.md")
        XCTAssertEqual(MarkdownImageDataCollector.referencedLocalImageURLs(from: document, content: markdown), [image])
        XCTAssertNotNil(MarkdownImageDataCollector.collectImageData(from: document, content: markdown)["photo (1).png"])
        let large = root.appendingPathComponent("large.png")
        try Data(repeating: 0, count: 2 * 1024 * 1024 + 1).write(to: large)
        XCTAssertEqual(MarkdownImageDataCollector.referencedLocalImageURLs(from: document, content: "![large](large.png)"), [large])
    }
}

extension MarkdownImageDataCollectorTests {
    /// Quick Look can read only inside the user's home folder; a notice must name the real reason.
    func testUnreadableImageCauseNamesLocationAbsolutePathAndMissingFile() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let elsewhere = root.appendingPathComponent("tmp")
        for folder in [home.appendingPathComponent("notes"), elsewhere] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data([1]).write(to: home.appendingPathComponent("notes/shown.png"))
        try Data([1]).write(to: elsewhere.appendingPathComponent("beside.png"))
        let inside = home.appendingPathComponent("notes/note.md")
        let outside = elsewhere.appendingPathComponent("note.md")
        func cause(_ document: URL, _ markdown: String) -> UnreadableImageCause? {
            MarkdownImageDataCollector.unreadableImageCause(from: document, content: markdown, readableRoots: [home])
        }

        XCTAssertNil(cause(inside, "![ok](shown.png)\n![web](https://example.com/a.png)\n![data](data:image/png;base64,AA==)"))
        XCTAssertEqual(cause(outside, "![beside](beside.png)"), .outsideReadableFolders, "An image next to a document outside the home folder")
        XCTAssertEqual(cause(inside, "![up](../../tmp/beside.png)"), .outsideReadableFolders, "A relative path that leaves the home folder")
        XCTAssertEqual(cause(inside, "![abs](\(home.appendingPathComponent("notes/shown.png").path))"), .absolutePath)
        XCTAssertEqual(cause(inside, "![gone](missing.png)"), .notFound)
        XCTAssertNil(cause(inside, "![not an image](notes.txt)"), "Only image references are classified")
        XCTAssertEqual(cause(inside, "![gone](missing.png)\n![abs](/x/y.png)\n![up](../../tmp/beside.png)"), .outsideReadableFolders,
                       "Location outranks an absolute path, which outranks a missing file")
        XCTAssertEqual(cause(inside, "![gone](missing.png)\n![abs](/x/y.png)"), .absolutePath)
    }

    func testUnreadableImageGuidanceNamesTheCauseAndTheApp() {
        XCTAssertTrue(UnreadableImageCause.outsideReadableFolders.guidance.contains("home folder"))
        XCTAssertTrue(UnreadableImageCause.absolutePath.guidance.contains("relative to the document"))
        XCTAssertTrue(UnreadableImageCause.notFound.guidance.contains("not found"))
        for cause in UnreadableImageCause.allCases {
            XCTAssertTrue(cause.guidance.contains("Open the document in FluxMarkdown"), "\(cause)")
            XCTAssertFalse(cause.guidance.contains("preview limits"), "\(cause): a location or a missing file is not a size limit")
        }
    }

    func testUnreadableImageCauseHandlesEmptyRootsFileURLsSymlinksAndPermissionDenied() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("home")
        let notes = home.appendingPathComponent("notes")
        let locked = notes.appendingPathComponent("locked")
        let elsewhere = root.appendingPathComponent("tmp")
        for folder in [locked, elsewhere] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }

        let shown = notes.appendingPathComponent("shown.png")
        let hidden = locked.appendingPathComponent("secret.png")
        let outsideImg = elsewhere.appendingPathComponent("beside.png")
        try Data([1]).write(to: shown)
        try Data([1]).write(to: hidden)
        try Data([1]).write(to: outsideImg)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)

        let escapedLink = notes.appendingPathComponent("escaped.png")
        try FileManager.default.createSymbolicLink(at: escapedLink, withDestinationURL: outsideImg)

        let brokenLink = notes.appendingPathComponent("broken.png")
        try FileManager.default.createSymbolicLink(atPath: brokenLink.path, withDestinationPath: "does-not-exist.png")

        let doc = notes.appendingPathComponent("note.md")

        // Empty readableRoots (e.g. getpwuid failure) must not falsely blame outsideReadableFolders.
        XCTAssertNil(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: "![ok](shown.png)", readableRoots: []))
        XCTAssertEqual(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: "![gone](missing.png)", readableRoots: []), .notFound)
        XCTAssertEqual(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: "![abs](/tmp/a.png)", readableRoots: []), .absolutePath)

        // file:// URLs and percent-encoded absolute paths are absolute paths Quick Look cannot load.
        XCTAssertEqual(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: "![file](\(shown.absoluteString))", readableRoots: [home]), .absolutePath)
        XCTAssertEqual(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: "![enc](/Users/test/my%20folder/pic.png)", readableRoots: [home]), .absolutePath)

        // Symlink inside home pointing outside home is outsideReadableFolders; broken symlink is notFound.
        XCTAssertEqual(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: "![esc](escaped.png)", readableRoots: [home]), .outsideReadableFolders)
        XCTAssertEqual(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: "![brk](broken.png)", readableRoots: [home]), .notFound)

        // Permission-denied (EACCES) file inside home must not be misreported as notFound.
        if geteuid() != 0 {
            XCTAssertNil(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: "![locked](locked/secret.png)", readableRoots: [home]))
        }
    }
}

final class LocalResourceDiagnosticsTests: XCTestCase {
    func testReadFailuresAreClassifiedWithoutPaths() {
        XCTAssertEqual(LocalResourceDiagnostics.category(CocoaError(.fileReadNoPermission)), "permission-denied")
        XCTAssertEqual(LocalResourceDiagnostics.category(CocoaError(.fileReadNoSuchFile)), "missing-file")
        XCTAssertEqual(LocalResourceDiagnostics.category(CocoaError(.fileReadTooLarge)), "resource-limit")
        XCTAssertEqual(LocalResourceDiagnostics.category(NSError(domain: NSPOSIXErrorDomain, code: 13)), "permission-denied")
    }
}
