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
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="))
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
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="))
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

extension MarkdownImageDataCollectorTests {
    func testCodeBlocksInlineCodeAndHTMLCommentsDoNotConsumeBudgetOrTriggerUnreadableCauses() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let real = root.appendingPathComponent("real.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: real)
        let doc = root.appendingPathComponent("doc.md")
        let markdown = """
        ```markdown
        ![fake abs](/Users/evil/secret.png)
        ![fake missing](does-not-exist.png)
        <img src="also-missing.png">
        ```

        Inline code: `![inline-fake](nope.png)` and `<img src="/abs/nope.png">`

        <!-- ![commented](comment-missing.png) <img src="/abs/comment.png"> -->

        ![real](real.png)
        """

        XCTAssertNil(
            MarkdownImageDataCollector.unreadableImageCause(from: doc, content: markdown, readableRoots: [root]),
            "Example images inside code fences, inline code, or HTML comments must not trigger Quick Look unreadable-image notices"
        )
        let urls = MarkdownImageDataCollector.referencedLocalImageURLs(from: doc, content: markdown)
        XCTAssertEqual(urls, [real])
    }

    func testNestedAltBracketsParenthesizedTitlesQueryFragmentsAndHTMLSyntax() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let files = [
            "nested.png",
            "titled.png",
            "query.png",
            "theme.svg",
            "screenshot #1.png",
            "a&b.png",
            "dark.png",
            "dark@2x.png",
            "light.png",
        ]
        for name in files {
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: root.appendingPathComponent(name))
        }

        let doc = root.appendingPathComponent("doc.md")
        let markdown = """
        ![See [Figure 1]](nested.png)
        ![Titled](titled.png (My Title))
        ![Query](query.png?raw=true)
        ![Theme](theme.svg#gh-dark-mode-only)
        ![Hash](<screenshot #1.png>)
        <img src="a&amp;b.png">
        <picture>
          <source media="(prefers-color-scheme: dark)" srcset="dark.png 1x, dark@2x.png 2x">
          <img src="light.png">
        </picture>
        """

        let urls = MarkdownImageDataCollector.referencedLocalImageURLs(from: doc, content: markdown)
        for name in files {
            XCTAssertTrue(
                urls.contains(root.appendingPathComponent(name).standardizedFileURL),
                "Expected collector to authorize \(name)"
            )
        }
    }

    func testFileURLsAndAncestorDirectorySymlinksAreAuthorizedWithinAllowedFolders() throws {
        let rawTmp = URL(fileURLWithPath: "/tmp/flux-audit-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawTmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rawTmp) }

        let img1 = rawTmp.appendingPathComponent("one.png")
        let img2 = rawTmp.appendingPathComponent("two.png")
        let outsideDir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let outsideImg = outsideDir.appendingPathComponent("outside.png")
        let fileSymlink = rawTmp.appendingPathComponent("escaped.png")
        try Data([1]).write(to: img1)
        try Data([1]).write(to: img2)
        try Data([1]).write(to: outsideImg)
        try FileManager.default.createSymbolicLink(at: fileSymlink, withDestinationURL: outsideImg)

        let doc = rawTmp.appendingPathComponent("note.md")
        let markdown = """
        ![abs via /tmp](\(img1.path))
        ![file url](file://\(img2.path))
        ![file url outside](file://\(outsideImg.path))
        ![file symlink](\(fileSymlink.path))
        """

        let urls = MarkdownImageDataCollector.referencedLocalImageURLs(
            from: doc,
            content: markdown,
            absoluteImageFolders: [rawTmp]
        )
        XCTAssertTrue(urls.contains(img1.resolvingSymlinksInPath().standardizedFileURL), "Ancestor symlink /tmp -> /private/tmp must not block authorized files")
        XCTAssertTrue(urls.contains(img2.resolvingSymlinksInPath().standardizedFileURL), "file:// URL inside authorized folder must be allowed")
        XCTAssertFalse(urls.contains(outsideImg.resolvingSymlinksInPath().standardizedFileURL), "file:// URL outside authorized folder must remain blocked")
        XCTAssertFalse(urls.contains(fileSymlink.resolvingSymlinksInPath().standardizedFileURL), "File-level symlink escape must remain blocked")
    }

    func testSupportsModernNativeWebKitImageFormatsAndHostAppStreamingBudget() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let extraFormats = ["a.avif", "b.heic", "c.heif", "d.bmp", "e.ico", "f.tiff", "g.tif", "h.apng", "i.jfif"]
        for name in extraFormats {
            try Data([1, 2, 3, 4]).write(to: root.appendingPathComponent(name))
        }
        let doc = root.appendingPathComponent("formats.md")
        let md = extraFormats.map { "![\($0)](\($0))" }.joined(separator: "\n")
        let urls = MarkdownImageDataCollector.referencedLocalImageURLs(from: doc, content: md)
        XCTAssertEqual(urls.count, extraFormats.count, "All native WebKit image formats must be supported")

        // Host App streaming limit supports >32 images while Quick Look default remains 32.
        for i in 1...40 {
            try Data([1]).write(to: root.appendingPathComponent("shot-\(i).png"))
        }
        let manyMD = (1...40).map { "![s\($0)](shot-\($0).png)" }.joined(separator: "\n")
        let quickLookURLs = MarkdownImageDataCollector.referencedLocalImageURLs(from: doc, content: manyMD, limits: .default)
        let hostAppURLs = MarkdownImageDataCollector.referencedLocalImageURLs(from: doc, content: manyMD, limits: .hostApp)
        XCTAssertEqual(quickLookURLs.count, 32)
        XCTAssertEqual(hostAppURLs.count, 40)
    }

    func testCLIExporterAuthorizesDocumentFolderAbsoluteImagesAndHostLimits() throws {
        // T-F20: Exercise CLIExporter's ACTUAL shared image-analysis and scheme-handler setup
        // entry points against a sibling absolute image, an outside absolute image, an inline SVG,
        // and 33 small relative PNGs (exceeding Quick Look's 32-image limit).
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-cli-img-tf20-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let docDir = tempRoot.appendingPathComponent("doc", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: docDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let tinyPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        let siblingAbs = docDir.appendingPathComponent("sibling-abs.png")
        let outsideAbs = outsideDir.appendingPathComponent("outside-abs.png")
        let inlineSVG = docDir.appendingPathComponent("inline.svg")
        try tinyPNG.write(to: siblingAbs)
        try tinyPNG.write(to: outsideAbs)
        try Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"></svg>".utf8).write(to: inlineSVG)

        var relativePNGs: [URL] = []
        for i in 1...33 {
            let url = docDir.appendingPathComponent(String(format: "shot-%02d.png", i))
            try tinyPNG.write(to: url)
            relativePNGs.append(url)
        }

        let docURL = docDir.appendingPathComponent("report.md")
        var lines: [String] = [
            "![sib](\(siblingAbs.path))",
            "![out](\(outsideAbs.path))",
            "![svg](inline.svg)",
        ]
        for i in 1...33 {
            lines.append(String(format: "![s%02d](shot-%02d.png)", i, i))
        }
        let markdown = lines.joined(separator: "\n")
        try Data(markdown.utf8).write(to: docURL)

        let analysis = try XCTUnwrap(CLIExporter.analyzeImagesForExport(fileURL: docURL, content: markdown))
        let handler = CLIExporter.makeConfiguredLocalSchemeHandler(analysis: analysis, inputURL: docURL)

        XCTAssertEqual(handler.limits, .hostApp, "T-F20: CLIExporter handler must use .hostApp limits")

        let canonicalSibling = siblingAbs.resolvingSymlinksInPath().standardizedFileURL
        let canonicalOutside = outsideAbs.resolvingSymlinksInPath().standardizedFileURL
        let canonicalSVG = inlineSVG.resolvingSymlinksInPath().standardizedFileURL
        let canonical33rd = relativePNGs[32].resolvingSymlinksInPath().standardizedFileURL

        XCTAssertTrue(analysis.allowedFileURLs.contains(canonicalSibling),
                      "T-F20: CLIExporter must authorize absolute images inside the input document's folder")
        XCTAssertTrue(handler.allowedFileURLs.contains(canonicalSibling),
                      "T-F20: LocalSchemeHandler must receive the authorized sibling absolute image")
        XCTAssertFalse(analysis.allowedFileURLs.contains(canonicalOutside),
                       "T-F20: CLIExporter must deny absolute images outside the input document's folder")
        XCTAssertFalse(handler.allowedFileURLs.contains(canonicalOutside),
                       "T-F20: LocalSchemeHandler must not authorize outside absolute images")
        XCTAssertTrue(analysis.allowedFileURLs.contains(canonical33rd),
                      "T-F20: CLIExporter must use .hostApp limit (>32 images) so the 33rd eligible image is authorized")
        XCTAssertTrue(handler.allowedFileURLs.contains(canonical33rd))
        XCTAssertEqual(analysis.allowedFileURLs.count, 35,
                       "Expected 1 sibling absolute PNG + 1 SVG + 33 relative PNGs = 35 authorized files")
        XCTAssertTrue(analysis.allowedFileURLs.contains(canonicalSVG))
        XCTAssertNotNil(analysis.inlinePayload.resolvedDataURL(for: "inline.svg"),
                        "Eligible SVG should be inlined by CLIExporter")
        XCTAssertNil(analysis.inlinePayload.resolvedDataURL(for: siblingAbs.path),
                     "Raster PNG should stream via local-md:// rather than inline Base64 in CLIExporter")

        // TSV documents skip Markdown image collection and authorize zero local image URLs.
        let tsvURL = docDir.appendingPathComponent("data.tsv")
        let tsvAnalysis = CLIExporter.analyzeImagesForExport(fileURL: tsvURL, content: "a\tb\n1\t2\n")
        XCTAssertNil(tsvAnalysis)
        let tsvHandler = CLIExporter.makeConfiguredLocalSchemeHandler(analysis: tsvAnalysis, inputURL: tsvURL)
        XCTAssertEqual(tsvHandler.limits, .hostApp)
        XCTAssertTrue(tsvHandler.allowedFileURLs.isEmpty)
    }

    // MARK: - Wave 1 Regressions (I1, I2, I3, I5, I6, I7, I8, F9, F11)

    func testMalformedInputsScaleLinearlyWithoutQuadraticBlowup() {
        let sizes = [500, 1000, 2000]
        var unmatchedBracketOps: [Int] = []
        var unclosedCommentOps: [Int] = []
        for n in sizes {
            let brackets = String(repeating: "![unclosed ", count: n)
            unmatchedBracketOps.append(MarkdownImageDataCollector.scanImagePathMatchesForTesting(in: brackets).operations)

            let comments = String(repeating: "<!-- unclosed ", count: n)
            unclosedCommentOps.append(MarkdownImageDataCollector.scanImagePathMatchesForTesting(in: comments).operations)
        }
        // 4x input must remain well below 6x operations (quadratic would be ~16x).
        XCTAssertLessThan(Double(unmatchedBracketOps[2]) / Double(max(1, unmatchedBracketOps[0])), 6.0)
        XCTAssertLessThan(Double(unclosedCommentOps[2]) / Double(max(1, unclosedCommentOps[0])), 6.0)
    }

    func testCodeAndCommentMaskingMatchesCommonMarkBoundaries() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let real1 = root.appendingPathComponent("between-ticks.png")
        let real2 = root.appendingPathComponent("after-quote.png")
        let real3 = root.appendingPathComponent("after-comment.png")
        for url in [real1, real2, real3] { try Data([1, 2, 3]).write(to: url) }

        let doc = root.appendingPathComponent("doc.md")
        let markdown = """
        Paragraph with an unmatched ` backtick.

        ![real1](between-ticks.png)

        Another paragraph with an unmatched ` backtick.

        > ```
        > ![inside-quote-fence](missing-in-quote.png)

        ![real2](after-quote.png)

        <!--
        ```
        -->

        ![real3](after-comment.png)

        Example indented code:

            ![indented-example](missing-indented.png)
        """

        let urls = MarkdownImageDataCollector.referencedLocalImageURLs(from: doc, content: markdown)
        XCTAssertEqual(urls, Set([real1, real2, real3]))
        XCTAssertNil(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: markdown, readableRoots: [root]))
    }

    func testExactHTMLAttributeTokenizationAndSinglePassEntityDecoding() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let real = root.appendingPathComponent("real.png")
        let gtAlt = root.appendingPathComponent("gt-alt.png")
        let ampMd = root.appendingPathComponent("a&b.png")
        let literalEntity = root.appendingPathComponent("a&#35;b.png")
        let upperHex = root.appendingPathComponent("hex#1.png")
        for url in [real, gtAlt, ampMd, literalEntity, upperHex] {
            try Data([1, 2, 3]).write(to: url)
        }

        let doc = root.appendingPathComponent("doc.md")
        // Separate Markdown image from surrounding standalone <img> lines with blank lines per
        // CommonMark §4.6 (type-7 HTML blocks end on a blank line; Q29-07 excludes HTML block bodies
        // from Markdown image scanning to match markdown-it/WebKit).
        let markdown = """
        <img data-src="placeholder.png" src="real.png">
        <img alt="a > b" src="gt-alt.png">

        ![md-amp](a&amp;b.png)

        <img src="a&amp;#35;b.png">
        <img src="hex&#X23;1.png">
        """

        let urls = MarkdownImageDataCollector.referencedLocalImageURLs(from: doc, content: markdown)
        XCTAssertEqual(urls, Set([real, gtAlt, ampMd, literalEntity, upperHex]))
        XCTAssertNil(MarkdownImageDataCollector.unreadableImageCause(from: doc, content: markdown, readableRoots: [root]))
    }

    func testWHATWGSrcsetParsingAndMixedPercentEscapes() throws {
        XCTAssertEqual(
            MarkdownImageDataCollector.extractSrcsetURLs(from: "low,fi.png 1x, hi.png 2x"),
            ["low,fi.png", "hi.png"]
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.extractSrcsetURLs(from: "data:image/gif;base64,R0lGODlh, hi.png 2x"),
            ["data:image/gif;base64,R0lGODlh", "hi.png"]
        )
        XCTAssertEqual(
            MarkdownImageDataCollector.extractSrcsetURLs(from: "a.png\u{0C}1x,\u{0C}b.png\u{0C}2x"),
            ["a.png", "b.png"]
        )
        XCTAssertEqual(MarkdownImageDataCollector.decodePercentEscapesLenient("a%20b%.png"), "a b%.png")

        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let mixed = root.appendingPathComponent("a b%.png")
        try Data([1, 2, 3]).write(to: mixed)
        let doc = root.appendingPathComponent("doc.md")
        let urls = MarkdownImageDataCollector.referencedLocalImageURLs(from: doc, content: "![mixed](a%20b%.png)")
        XCTAssertEqual(urls, [mixed])
    }

    func testInlineAliasDeduplicationAndSerializedIPCBudget() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let one = root.appendingPathComponent("one.png")
        let two = root.appendingPathComponent("two.png")
        try Data([1, 2, 3, 4]).write(to: one)
        try Data([5, 6, 7, 8]).write(to: two)

        let doc = root.appendingPathComponent("doc.md")
        // Two spellings of `one.png` plus `two.png` -> must NOT double-charge `one.png` against maxImageCount=2.
        let md = "![a](one.png)\n![b](./one.png)\n![c](one.png?v=1)\n![d](two.png)"
        let analysis = MarkdownImageDataCollector.analyze(
            from: doc,
            content: md,
            limits: MarkdownImageDataCollector.Limits(maxImageCount: 2, maxImageBytes: 64, maxTotalBytes: 128)
        )
        XCTAssertEqual(analysis.inlinePayload.assets.count, 2, "Canonical assets stored once each")
        XCTAssertNotNil(analysis.inlinePayload.resolvedDataURL(for: "one.png"))
        XCTAssertNotNil(analysis.inlinePayload.resolvedDataURL(for: "one.png?v=1"))
        XCTAssertNotNil(analysis.inlinePayload.resolvedDataURL(for: "two.png"))

        // Tiny serialized IPC budget must stop adding oversized entries cleanly.
        let capped = MarkdownImageDataCollector.analyze(
            from: doc,
            content: md,
            limits: MarkdownImageDataCollector.Limits(
                maxImageCount: 2,
                maxImageBytes: 64,
                maxTotalBytes: 128,
                maxInlineTotalBytes: 128,
                maxSerializedIPCBytes: 85
            )
        )
        XCTAssertLessThan(capped.inlinePayload.assets.count, 2)
    }

    func testFeedbackReproductionRejectsCaseVariantReservedNamesAndTranslatesTailLineOffset() throws {
        XCTAssertNil(FeedbackReproduction.relativeName("Document.md"))
        XCTAssertNil(FeedbackReproduction.relativeName("SAMPLE.MD"))
        XCTAssertNil(FeedbackReproduction.relativeName("Diagnostics.txt"))
        XCTAssertNil(FeedbackReproduction.relativeName("Manifest.json"))
        XCTAssertEqual(FeedbackReproduction.relativeName("assets/pic.png"), "assets/pic.png")

        // Tail-window line offset translation (including document-global lines > 1,000,000).
        let tailDoc = "tail line 1\nfailing line 2\ntail line 3"
        let ctx = FeedbackMaterialContext.captured(
            document: tailDoc,
            url: nil,
            first: 1_000_502,
            last: 1_000_502,
            startLineOffset: 1_000_500
        )
        XCTAssertEqual(ctx.sample, "failing line 2")
        XCTAssertEqual(ctx.startLineOffset, 1_000_500)
    }
}
