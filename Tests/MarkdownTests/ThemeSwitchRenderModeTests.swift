import AppKit
import WebKit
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
            contentUnchanged: currentContent.utf8.elementsEqual(previousContent.utf8) && !previousContent.isEmpty,
            fileURLUnchanged: true,
            truncatedUnchanged: true,
            featuresUnchanged: true,
            presentationUnchanged: true
        )
        if onlyThemeChanged {
            // Exercise the real production theme JS builder used by MarkdownWebView (P3-06).
            return RenderExecutionPolicy.updateThemeJavaScript(for: appearanceMode)
        } else {
            return "window.renderMarkdown(...);"
        }
    }

    func testProductionUpdateThemeJavaScriptMatchesAllAppearanceModes() {
        XCTAssertEqual(RenderExecutionPolicy.updateThemeJavaScript(for: .dark), "window.updateTheme('dark');")
        XCTAssertEqual(RenderExecutionPolicy.updateThemeJavaScript(for: .light), "window.updateTheme('light');")
        XCTAssertEqual(RenderExecutionPolicy.updateThemeJavaScript(for: .system), "window.updateTheme('system');")
    }

    func testThemeOnlyChange_callsUpdateTheme_lightToDark() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .dark)
        XCTAssertEqual(js, "window.updateTheme('dark');")
    }

    func testThemeOnlyChange_callsUpdateTheme_darkToLight() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .light)
        XCTAssertEqual(js, "window.updateTheme('light');")
    }

    func testThemeOnlyChange_callsUpdateTheme_system() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "# Hello", appearanceMode: .system)
        XCTAssertEqual(js, "window.updateTheme('system');")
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

    func testFirstLoad_noHistory_callsFullRender() {
        let js = resolveThemeJS(currentContent: "# Hello", previousContent: "", appearanceMode: .dark)
        XCTAssertTrue(js.contains("renderMarkdown"))
    }

    func testDiskReloadPolicyBypassesThemeOnlyFastPathEvenWhenMarkdownTextIsUnchanged() {
        XCTAssertTrue(RenderExecutionPolicy.diskReloadForcesFullRender)
        XCTAssertFalse(
            RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
                forceFullRender: RenderExecutionPolicy.diskReloadForcesFullRender,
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
            forceFullRender: RenderExecutionPolicy.diskReloadForcesFullRender
        )
        XCTAssertTrue(js.contains("renderMarkdown"))
        XCTAssertFalse(js.contains("updateTheme"))
    }

    func testDiskReloadRefreshesAllowlistWhenReferencedImagesAppearLaterWithoutMarkdownEdits() async throws {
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

        // B10-38: Drive the REAL production MarkdownWebView.Coordinator + LocalSchemeHandler +
        // reloadFromDisk path so broken reload wiring or missing allowlist updates are caught directly.
        let handler = LocalSchemeHandler()
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(handler, forURLScheme: "local-md")
        let webView = NativeMagnifyingWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: config)
        let coordinator = MarkdownWebView.Coordinator()
        coordinator.currentWebView = webView
        coordinator.seedCommittedRenderForThemeTesting(
            webView: webView,
            content: markdown,
            fileURL: docURL,
            appearanceMode: .light,
            resolvedTheme: "light"
        )

        var recordedRenderScripts: [String] = []
        var recordedThemeCalls = 0
        coordinator.themeJavaScriptEvaluatorForTesting = { _, cb in
            recordedThemeCalls += 1
            cb(nil, nil)
        }
        coordinator.renderJavaScriptEvaluatorForTesting = { script, cb in
            recordedRenderScripts.append(script)
            cb(.success(["status": "completed", "hasInlineError": false]))
        }

        // Initial production disk reload with only img01 present.
        let firstDone = expectation(description: "first production disk reload")
        coordinator.triggerReloadFromDiskForTesting(url: docURL, force: true) { ok in
            XCTAssertEqual(ok, true)
            firstDone.fulfill()
        }
        await fulfillment(of: [firstDone], timeout: 5.0)
        XCTAssertEqual(recordedRenderScripts.count, 1)
        XCTAssertTrue(recordedRenderScripts[0].contains("window.renderMarkdown("))
        XCTAssertNotNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img1URL.path)?v=1")!))
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img2URL.path)?v=1")!))
        XCTAssertNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img3URL.path)?v=1")!))

        // Later img02 and img03 finish writing while the Markdown text stays IDENTICAL.
        try pngHeader.write(to: img2URL)
        try pngHeader.write(to: img3URL)

        // Production reload MUST bypass the theme-only fast path, update LocalSchemeHandler itself,
        // and request a full window.renderMarkdown(...) without the test touching handler.allowedFileURLs!
        let secondDone = expectation(description: "second production disk reload")
        coordinator.triggerReloadFromDiskForTesting(url: docURL, force: true) { ok in
            XCTAssertEqual(ok, true)
            secondDone.fulfill()
        }
        await fulfillment(of: [secondDone], timeout: 5.0)

        XCTAssertEqual(recordedThemeCalls, 0, "Disk reload with unchanged Markdown must NOT take theme-only fast path")
        XCTAssertEqual(recordedRenderScripts.count, 2, "Disk reload must invoke full renderMarkdown a second time")
        XCTAssertTrue(recordedRenderScripts[1].contains("window.renderMarkdown("))
        XCTAssertNotNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img1URL.path)?v=2")!))
        XCTAssertNotNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img2URL.path)?v=2")!))
        XCTAssertNotNil(handler.resolveContainedFileURL(from: URL(string: "local-md://\(img3URL.path)?v=2")!))
    }

    func testMarkdownWebViewReloadFromDiskBindsRealProductionReloadPolicyAndThemeBuilder() throws {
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
            "MarkdownWebView must delegate theme-only fast-path check to RenderExecutionPolicy."
        )
        XCTAssertTrue(
            source.contains("RenderExecutionPolicy.updateThemeJavaScript(for:"),
            "MarkdownWebView must call the shared production updateThemeJavaScript builder (P3-06)."
        )
        XCTAssertTrue(
            source.contains("forceFullRender: RenderExecutionPolicy.diskReloadForcesFullRender"),
            "MarkdownWebView.reloadFromDisk must bind directly to diskReloadForcesFullRender (P3-06)."
        )
    }
}
