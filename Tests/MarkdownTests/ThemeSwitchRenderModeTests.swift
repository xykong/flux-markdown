import XCTest

@MainActor
final class ThemeSwitchRenderModeTests: XCTestCase {

    private let baseFeatures = RenderFeatureConfiguration(
        fontSize: 16,
        mermaid: true,
        katex: true,
        emoji: true,
        typst: true,
        codeTheme: "default"
    )

    private func resolveThemeJS(
        currentContent: String,
        previousContent: String,
        appearanceMode: AppearanceMode,
        viewMode: ViewMode = .preview,
        forceFullRender: Bool = false
    ) -> String {
        let onlyThemeChanged = RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
            forceFullRender: forceFullRender,
            isPreviewMode: viewMode == .preview,
            wasPreviewMode: viewMode == .preview,
            renderingPositionContent: false,
            contentUnchanged: currentContent == previousContent && !previousContent.isEmpty,
            fileURLUnchanged: true,
            truncatedUnchanged: true,
            featuresUnchanged: true,
            presentationUnchanged: true
        )
        if onlyThemeChanged {
            let theme: String
            switch appearanceMode {
            case .dark:   theme = "dark"
            case .light:  theme = "light"
            case .system: theme = "system"
            }
            return "window.updateTheme('\(theme)');"
        } else {
            return "window.renderMarkdown(...);"
        }
    }

    func testThemeOnlyChange_callsUpdateTheme_lightToDark() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .dark)
        XCTAssertTrue(js.contains("updateTheme"))
        XCTAssertFalse(js.contains("renderMarkdown"))
    }

    func testThemeOnlyChange_callsUpdateTheme_darkToLight() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .light)
        XCTAssertTrue(js.contains("updateTheme"))
        XCTAssertFalse(js.contains("renderMarkdown"))
    }

    func testThemeOnlyChange_callsUpdateTheme_system() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .system)
        XCTAssertTrue(js.contains("updateTheme"))
        XCTAssertFalse(js.contains("renderMarkdown"))
    }

    func testContentChange_callsFullRenderMarkdown() {
        let js = resolveThemeJS(currentContent: "# New", previousContent: "# Old", appearanceMode: .dark)
        XCTAssertTrue(js.contains("renderMarkdown"))
        XCTAssertFalse(js.contains("updateTheme"))
    }

    func testSourceViewMode_alwaysFullRender() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .dark, viewMode: .source)
        XCTAssertFalse(js.contains("updateTheme"))
    }

    func testUpdateTheme_passesDarkTheme() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .dark)
        XCTAssertTrue(js.contains("'dark'"))
    }

    func testUpdateTheme_passesLightTheme() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .light)
        XCTAssertTrue(js.contains("'light'"))
    }

    func testUpdateTheme_passesSystemTheme() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .system)
        XCTAssertTrue(js.contains("'system'"))
    }

    func testFirstLoad_noHistory_callsFullRender() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "", appearanceMode: .dark)
        XCTAssertTrue(js.contains("renderMarkdown"))
    }

    func testForceFullRender_bypassesThemeOnlyFastPathEvenWhenMarkdownTextIsUnchanged() {
        XCTAssertFalse(
            RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
                forceFullRender: true,
                isPreviewMode: true,
                wasPreviewMode: true,
                renderingPositionContent: false,
                contentUnchanged: true,
                fileURLUnchanged: true,
                truncatedUnchanged: true,
                featuresUnchanged: true,
                presentationUnchanged: true
            ),
            "Explicit disk reload (Cmd+R or filesystem reload) must bypass the theme-only fast path so newly created or updated local images are re-scanned and rendered."
        )
        let js = resolveThemeJS(
            currentContent: "# Hello",
            previousContent: "# Hello",
            appearanceMode: .light,
            forceFullRender: true
        )
        XCTAssertTrue(js.contains("renderMarkdown"))
        XCTAssertFalse(js.contains("updateTheme"))
    }

    func testDiskReloadRefreshesAllowlistWhenReferencedImagesAppearLaterWithoutMarkdownEdits() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flux-reload-images-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let docURL = tempDir.appendingPathComponent("design.md")
        let img1URL = tempDir.appendingPathComponent("img01.png")
        let img2URL = tempDir.appendingPathComponent("img02.png")
        let img3URL = tempDir.appendingPathComponent("img03.png")
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // Initially only img01 exists when the markdown file is written.
        try pngHeader.write(to: img1URL)
        let markdown = """
        # Design

        ![Img 1](\(img1URL.path))
        ![Img 2](\(img2URL.path))
        ![Img 3](\(img3URL.path))
        """
        try markdown.write(to: docURL, atomically: true, encoding: .utf8)

        let handler = LocalSchemeHandler()
        handler.baseDirectory = tempDir
        handler.allowedFileURLs = MarkdownImageDataCollector.referencedLocalImageURLs(
            from: docURL,
            content: markdown,
            absoluteImageFolders: [tempDir]
        )

        XCTAssertNotNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img1URL.path)?v=1")!))
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img2URL.path)?v=1")!))
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img3URL.path)?v=1")!))

        // Later img02 and img03 finish writing while the markdown text stays identical.
        try pngHeader.write(to: img2URL)
        try pngHeader.write(to: img3URL)

        let useFastPath = RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
            forceFullRender: true,
            isPreviewMode: true,
            wasPreviewMode: true,
            renderingPositionContent: false,
            contentUnchanged: true,
            fileURLUnchanged: true,
            truncatedUnchanged: true,
            featuresUnchanged: baseFeatures == baseFeatures,
            presentationUnchanged: true
        )
        XCTAssertFalse(useFastPath)

        handler.allowedFileURLs = MarkdownImageDataCollector.referencedLocalImageURLs(
            from: docURL,
            content: markdown,
            absoluteImageFolders: [tempDir]
        )
        XCTAssertNotNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img1URL.path)?v=2")!))
        XCTAssertNotNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img2URL.path)?v=2")!))
        XCTAssertNotNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img3URL.path)?v=2")!))
    }

    func testMarkdownWebViewReloadFromDiskForcesFullRender() throws {
        var root = URL(fileURLWithPath: #filePath)
        while root.path != "/" && !FileManager.default.fileExists(atPath: root.appendingPathComponent("project.yml").path) {
            root.deleteLastPathComponent()
        }
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/Markdown/MarkdownWebView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(
            source.contains("RenderExecutionPolicy.shouldUseThemeOnlyFastPath("),
            "MarkdownWebView.executeRender must delegate its theme-only fast-path check to RenderExecutionPolicy."
        )
        XCTAssertTrue(
            source.contains("forceFullRender: true"),
            "MarkdownWebView.reloadFromDisk must force a full render so manual/disk reloads re-scan local images."
        )
    }
}
