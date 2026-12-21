import AppKit
import WebKit
import XCTest

final class HostExportAndMonitorTests: XCTestCase {
    private func projectRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - E01: CLI output collision & directory protection

    func testCLIRejectsOutputCollidingWithInputRawSymlinkOrDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-e01-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let realInput = dir.appendingPathComponent("notes.md")
        try "# Original".write(to: realInput, atomically: true, encoding: .utf8)

        let symlinkInput = dir.appendingPathComponent("alias.md")
        try FileManager.default.createSymbolicLink(at: symlinkInput, withDestinationURL: realInput)

        let hardlinkOutput = dir.appendingPathComponent("hardlink.pdf")
        try FileManager.default.linkItem(at: realInput, to: hardlinkOutput)

        let subdir = dir.appendingPathComponent("outdir", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)

        XCTAssertEqual(
            CLIExporter.validateOutputDestination(rawInputURL: realInput, resolvedInputURL: realInput, outputURL: realInput),
            .outputEqualsInput
        )
        XCTAssertEqual(
            CLIExporter.validateOutputDestination(rawInputURL: symlinkInput, resolvedInputURL: realInput, outputURL: symlinkInput),
            .outputEqualsInput
        )
        XCTAssertEqual(
            CLIExporter.validateOutputDestination(rawInputURL: symlinkInput, resolvedInputURL: realInput, outputURL: realInput),
            .outputEqualsInput
        )
        XCTAssertEqual(
            CLIExporter.validateOutputDestination(rawInputURL: realInput, resolvedInputURL: realInput, outputURL: hardlinkOutput),
            .outputEqualsInput,
            "Hardlink sharing the input file's device/inode must be rejected"
        )
        XCTAssertEqual(
            CLIExporter.validateOutputDestination(rawInputURL: realInput, resolvedInputURL: realInput, outputURL: subdir),
            .outputIsDirectory
        )

        let validOutput = dir.appendingPathComponent("notes.pdf")
        XCTAssertNil(
            CLIExporter.validateOutputDestination(rawInputURL: realInput, resolvedInputURL: realInput, outputURL: validOutput)
        )
    }

    func testCLIExporterRejectsSameInputOutputBeforeRenderingAndPreservesSource() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-e01-run-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let input = dir.appendingPathComponent("source.md")
        try "# Keep Me".write(to: input, atomically: true, encoding: .utf8)

        let exited = expectation(description: "exporter exits non-zero")
        var code: Int32 = -1
        let exporter = CLIExporter(rawInputURL: input, outputURL: input, timeoutSeconds: 5) { exitCode in
            code = exitCode
            exited.fulfill()
        }
        exporter.run()
        wait(for: [exited], timeout: 3)

        XCTAssertNotEqual(code, 0)
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "# Keep Me")
    }

    // MARK: - E03, E04, E05: Structured, bounded, revision-verified HTML export assembly

    func testHTMLExportAssemblerEnforcesTotalOutputBudgetPreservesBodyTextAndDetectsModifiedImages() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("html-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let commaImage = dir.appendingPathComponent("a,b.png")
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47] + Array(repeating: UInt8(0x42), count: 256))
        try pngBytes.write(to: commaImage)

        let doc = dir.appendingPathComponent("doc.md")
        let analysis = MarkdownImageDataCollector.analyze(
            from: doc,
            content: "![ok](a,b.png)",
            limits: .hostApp,
            includeInlinePayload: false,
            absoluteImageFolders: [dir]
        )

        let handler = LocalSchemeHandler()
        handler.limits = .hostApp
        handler.setAuthorizedResources(
            analysis.authorizedResources,
            baseDirectory: analysis.canonicalBaseDirectory,
            prefixAliases: analysis.prefixAliases
        )
        let snapshot = handler.currentAuthorizedResourcesSnapshot()

        // E04: Body text and <a href> containing file:// URLs must NOT be mutated; filenames with commas resolve cleanly.
        let token0 = "__FLUX_IMG_TESTNONCE_0__"
        let bodyLink = "<a href=\"file://\(commaImage.path)\">raw link</a><code>local-md://\(commaImage.path)</code>"
        let pkg = HTMLExportPackage(
            html: "<html><body><img src=\"\(token0)\">\(bodyLink)</body></html>",
            slots: [
                ExportImageSlot(
                    token: token0,
                    attribute: "src",
                    required: true,
                    candidates: [ExportImageCandidate(url: "local-md://\(commaImage.path)?v=1", descriptor: nil, isLocal: true, fragment: nil)]
                )
            ]
        )
        let okResult = HTMLExportAssembler.assemble(package: pkg, snapshot: snapshot)
        guard case .success(let assembled) = okResult else {
            return XCTFail("Expected HTML assembly to succeed, got \(okResult)")
        }
        XCTAssertTrue(assembled.contains("src=\"data:image/png;base64,"))
        XCTAssertTrue(assembled.contains(bodyLink), "Non-slot links and code examples must stay verbatim")

        // W02 / S2-21: Mixed srcset with local + remote + missing optional middle candidate rebuilds cleanly without corrupting commas.
        let srcsetToken = "__FLUX_IMG_TESTNONCE_SRCSET__"
        let srcsetPkg = HTMLExportPackage(
            html: "<html><body><img srcset=\"\(srcsetToken)\"></body></html>",
            slots: [
                ExportImageSlot(
                    token: srcsetToken,
                    attribute: "srcset",
                    required: false,
                    candidates: [
                        ExportImageCandidate(url: "local-md://\(commaImage.path)", descriptor: "1x", isLocal: true, fragment: nil),
                        ExportImageCandidate(url: "local-md://\(dir.path)/missing.png", descriptor: "1.5x", isLocal: true, fragment: nil),
                        ExportImageCandidate(url: "https://example.com/hi.png", descriptor: "2x", isLocal: false, fragment: nil)
                    ]
                )
            ]
        )
        let srcsetResult = HTMLExportAssembler.assemble(package: srcsetPkg, snapshot: snapshot)
        guard case .success(let assembledSrcset) = srcsetResult else {
            return XCTFail("Expected mixed srcset assembly to succeed, got \(srcsetResult)")
        }
        XCTAssertTrue(assembledSrcset.contains("1x, https://example.com/hi.png 2x"))
        XCTAssertFalse(assembledSrcset.contains("1.5x"))

        // W05 / S2-21: Duplicate token in prose/code must be rejected rather than globally replaced.
        let dupPkg = HTMLExportPackage(
            html: "<html><body><img src=\"\(token0)\"><code>\(token0)</code></body></html>",
            slots: pkg.slots
        )
        if case .failure(.renderFailed) = HTMLExportAssembler.assemble(package: dupPkg, snapshot: snapshot) {
            // Expected
        } else {
            XCTFail("Expected .renderFailed for duplicate slot token collision")
        }

        // E03: Repeated references exceeding total output byte budget must fail cleanly instead of ballooning memory.
        var manySlots: [ExportImageSlot] = []
        var repeatedHTML = ""
        for i in 0..<20 {
            let tok = "__FLUX_IMG_TESTNONCE_\(i)__"
            repeatedHTML += "<img src=\"\(tok)\">"
            manySlots.append(
                ExportImageSlot(
                    token: tok,
                    attribute: "src",
                    required: true,
                    candidates: [ExportImageCandidate(url: "local-md://\(commaImage.path)", descriptor: nil, isLocal: true, fragment: nil)]
                )
            )
        }
        let budgetPkg = HTMLExportPackage(html: repeatedHTML, slots: manySlots)
        let budgetResult = HTMLExportAssembler.assemble(package: budgetPkg, snapshot: snapshot, maxTotalOutputBytes: 1500)
        if case .failure(.budgetExceeded) = budgetResult {
            // Expected
        } else {
            XCTFail("Expected .budgetExceeded for repeated image expansion, got \(budgetResult)")
        }

        // E05: Replacing the authorized image on disk after preview must be detected via revision check.
        let modifiedBytes = Data([0x89, 0x50, 0x4E, 0x47] + Array(repeating: UInt8(0x99), count: 512))
        try modifiedBytes.write(to: commaImage)
        let modifiedResult = HTMLExportAssembler.assemble(package: pkg, snapshot: snapshot)
        if case .failure(.resourceModified) = modifiedResult {
            // Expected
        } else {
            XCTFail("Expected .resourceModified when image changed after preview, got \(modifiedResult)")
        }
    }

    // MARK: - E06 / R2-05: RendererExportPreparation decodes unified candidate schema and awaits package

    func testRendererExportPreparationDecodesRenderFailedAndPackage() {
        XCTAssertEqual(RendererExportPreparation.decode(["status": "renderFailed"]), .renderFailed)
        XCTAssertNil(RendererExportPreparation.decode(["status": "renderFailed", "extra": "bad"]))
        XCTAssertTrue(RendererExportPreparation.htmlPackageScript.contains("await window.exportHTMLPackage()"))
        XCTAssertTrue(RendererExportPreparation.htmlPackageScript.contains("pkg.status !== 'ok'"))
        let decodedPkg = RendererExportPreparation.decode([
            "status": "ready",
            "html": "<img src=\"__T0__\">",
            "slots": [[
                "token": "__T0__",
                "attribute": "src",
                "required": true,
                "candidates": [[
                    "url": "local-md:///a.png",
                    "isLocal": true
                ]]
            ]]
        ])
        XCTAssertEqual(
            decodedPkg,
            .readyPackage(HTMLExportPackage(
                html: "<img src=\"__T0__\">",
                slots: [ExportImageSlot(
                    token: "__T0__",
                    attribute: "src",
                    required: true,
                    candidates: [ExportImageCandidate(url: "local-md:///a.png", descriptor: nil, isLocal: true, fragment: nil)]
                )]
            ))
        )
        // Old incompatible schema (`target`/`context`) must be rejected.
        XCTAssertNil(RendererExportPreparation.decode([
            "status": "ready",
            "html": "<img src=\"__T0__\">",
            "slots": [["token": "__T0__", "target": "local-md:///a.png", "required": true, "context": "src"]]
        ]))
    }

    // MARK: - E10: Stage-specific CLI error guidance

    func testCLIErrorGuidanceDistinguishesStagesAndBlockers() {
        let mathSummary = CLIErrorGuidance.summary(kind: .exportPDF, stage: .prepareExport, renderingBlocker: .math)
        let resourceSummary = CLIErrorGuidance.summary(kind: .rendererResources, stage: .loadRenderer)
        let readSummary = CLIErrorGuidance.summary(kind: .fileTooLarge, stage: .readInput)

        XCTAssertTrue(mathSummary.contains("Stage: prepare-export"))
        XCTAssertTrue(mathSummary.contains("mathematics"))
        XCTAssertTrue(resourceSummary.contains("Stage: load-renderer"))
        XCTAssertTrue(resourceSummary.contains("releases/latest"))
        XCTAssertTrue(readSummary.contains("Stage: read-input"))
        XCTAssertTrue(readSummary.contains("32 MiB"))
    }

    // MARK: - M03: Single-descriptor revision-consistent read

    func testBoundedFileReaderReadWithRevisionReturnsMatchingSnapshot() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rev-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("doc.md")
        try "Version 1".write(to: file, atomically: true, encoding: .utf8)
        let first = try BoundedFileReader.readWithRevision(file, maxBytes: 1024)
        XCTAssertEqual(String(decoding: first.data, as: UTF8.self), "Version 1")
        XCTAssertFalse(first.changedDuringRead)
        XCTAssertEqual(first.revision.size, 9)

        try "Version 2 longer".write(to: file, atomically: true, encoding: .utf8)
        let second = try BoundedFileReader.readWithRevision(file, maxBytes: 1024)
        XCTAssertNotEqual(first.revision, second.revision)
        XCTAssertEqual(String(decoding: second.data, as: UTF8.self), "Version 2 longer")
    }

    // MARK: - S01: UI language change invalidates theme-only fast path

    func testRenderFeatureConfigurationIncludesUILanguage() {
        let en = RenderFeatureConfiguration(fontSize: 16, mermaid: true, katex: true, emoji: true, typst: true, codeTheme: "default", uiLanguage: "en")
        let ar = RenderFeatureConfiguration(fontSize: 16, mermaid: true, katex: true, emoji: true, typst: true, codeTheme: "default", uiLanguage: "ar")
        XCTAssertNotEqual(en, ar)
        XCTAssertFalse(
            RenderExecutionPolicy.shouldUseThemeOnlyFastPath(
                forceFullRender: false,
                isPreviewMode: true,
                wasPreviewMode: true,
                renderingPositionContent: false,
                contentUnchanged: true,
                fileURLUnchanged: true,
                truncatedUnchanged: true,
                featuresUnchanged: en == ar,
                presentationUnchanged: true
            )
        )
    }

    // MARK: - M01, M07, E09 static structural verification on MarkdownWebView & CLIExporter

    func testHostSourceFixesMonitorFDLeakTimeoutPlacementAndPrivacyLogs() throws {
        let webViewSource = try String(
            contentsOf: projectRoot().appendingPathComponent("Sources/Markdown/MarkdownWebView.swift"),
            encoding: .utf8
        )
        let cliSource = try String(
            contentsOf: projectRoot().appendingPathComponent("Sources/Markdown/CLIExporter.swift"),
            encoding: .utf8
        )

        // M01: Immutable fd closed unconditionally in cancel handler; no shared mutable monitoredFileDescriptor.
        XCTAssertFalse(webViewSource.contains("monitoredFileDescriptor"))
        XCTAssertTrue(webViewSource.contains("let capturedFD = fd"))
        XCTAssertTrue(webViewSource.contains("close(capturedFD)"))

        // M07: Renderer timeout only armed when rendererBundleSchemeHandler exists.
        XCTAssertFalse(webViewSource.contains("coordinator.armRendererTimeout()\n        \n        if coordinator.rendererBundleSchemeHandler != nil"))

        // E09: No public localizedDescription or JS error string logs.
        XCTAssertFalse(cliSource.contains("CLIExporter JS: %{public}@"))
        XCTAssertTrue(cliSource.contains("CLIExporter JS: %{private}@"))
        XCTAssertFalse(webViewSource.contains("error.localizedDescription"))
    }
}
