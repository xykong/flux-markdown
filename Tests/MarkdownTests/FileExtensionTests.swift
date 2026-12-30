import XCTest
import UniformTypeIdentifiers

final class FileExtensionTests: XCTestCase {

    // MARK: - Helpers

    private var fixturesURL: URL {
        URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures")
    }

    /// Calls the real production `WebRendererHost.prepareRenderContent` entry point (P3-07).
    private func prepareProductionContent(_ content: String, fileExtension: String, isSourceView: Bool = false) -> String {
        let url = URL(fileURLWithPath: "/tmp/sample.\(fileExtension)")
        return WebRendererHost.prepareRenderContent(content, for: url, isSourceView: isSourceView)
    }

    // MARK: - Fixture Existence Tests

    func testFixtureExists_mmd_flowchart() {
        let url = fixturesURL.appendingPathComponent("test-mermaid.mmd")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test-mermaid.mmd fixture must exist")
    }

    func testFixtureExists_mmd_sequence() {
        let url = fixturesURL.appendingPathComponent("test-mermaid-sequence.mmd")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test-mermaid-sequence.mmd fixture must exist")
    }

    func testFixtureExists_mmd_gantt() {
        let url = fixturesURL.appendingPathComponent("test-mermaid-gantt.mmd")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test-mermaid-gantt.mmd fixture must exist")
    }

    func testFixtureExists_mdwn() {
        let url = fixturesURL.appendingPathComponent("test.mdwn")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test.mdwn fixture must exist")
    }

    func testFixtureExists_livemd() {
        let url = fixturesURL.appendingPathComponent("test.livemd")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test.livemd fixture must exist")
    }

    func testFixtureExists_mdc() {
        let url = fixturesURL.appendingPathComponent("test.mdc")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test.mdc fixture must exist")
    }

    func testFixtureExists_markdown() {
        let url = fixturesURL.appendingPathComponent("test.markdown")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test.markdown fixture must exist")
    }

    func testFixtureExists_mdown() {
        let url = fixturesURL.appendingPathComponent("test.mdown")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test.mdown fixture must exist")
    }

    func testFixtureExists_mkd() {
        let url = fixturesURL.appendingPathComponent("test.mkd")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test.mkd fixture must exist")
    }

    func testFixtureExists_mkdn() {
        let url = fixturesURL.appendingPathComponent("test.mkdn")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test.mkdn fixture must exist")
    }

    func testFixtureExists_mkdown() {
        let url = fixturesURL.appendingPathComponent("test.mkdown")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "test.mkdown fixture must exist")
    }

    // MARK: - Fixture Content Validity Tests

    func testFixtureContent_mmd_isNotEmpty() throws {
        let url = fixturesURL.appendingPathComponent("test-mermaid.mmd")
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       ".mmd fixture must not be empty")
    }

    func testFixtureContent_mmd_containsMermaidKeyword() throws {
        let url = fixturesURL.appendingPathComponent("test-mermaid.mmd")
        let content = try String(contentsOf: url, encoding: .utf8)
        let hasDiagramType = content.contains("graph") ||
                             content.contains("sequenceDiagram") ||
                             content.contains("flowchart") ||
                             content.contains("gantt") ||
                             content.contains("classDiagram") ||
                             content.contains("erDiagram") ||
                             content.contains("pie")
        XCTAssertTrue(hasDiagramType,
                      ".mmd fixture must contain a valid Mermaid diagram keyword")
    }

    func testFixtureContent_livemd_containsElixirCodeBlock() throws {
        let url = fixturesURL.appendingPathComponent("test.livemd")
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.contains("```elixir"),
                      ".livemd fixture must contain an Elixir code block")
    }

    func testFixtureContent_mdwn_isValidMarkdown() throws {
        let url = fixturesURL.appendingPathComponent("test.mdwn")
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.hasPrefix("#"),
                      ".mdwn fixture must start with a Markdown heading")
    }

    func testFixtureContent_mdc_isValidMarkdownRulesFile() throws {
        let url = fixturesURL.appendingPathComponent("test.mdc")
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       ".mdc fixture must not be empty")
        XCTAssertTrue(content.contains("rules"),
                      ".mdc fixture must contain valid Markdown rules content")
    }

    // MARK: - .mmd Content Wrapping Logic Tests (real WebRendererHost.prepareRenderContent)

    func testMmdWrapping_addsCorrectFencedBlock() {
        let raw = "graph TD\n    A --> B"
        let processed = prepareProductionContent(raw, fileExtension: "mmd")
        XCTAssertTrue(processed.hasPrefix("```mermaid\n"),
                      "Wrapped .mmd must start with ```mermaid newline")
        XCTAssertTrue(processed.hasSuffix("\n```"),
                      "Wrapped .mmd must end with newline ```")
        XCTAssertEqual(
            prepareProductionContent(raw, fileExtension: "mmd", isSourceView: true),
            raw,
            "Source View must preserve raw .mmd content without adding a Mermaid fence"
        )
    }

    func testMmdWrapping_preservesOriginalContent() {
        let raw = "graph LR\n    A[Start] --> B[End]"
        let processed = prepareProductionContent(raw, fileExtension: "mmd")
        XCTAssertTrue(processed.contains(raw),
                      "Wrapped .mmd must contain the original raw content verbatim")
    }

    func testMmdWrapping_exactFormat() {
        let raw = "graph TD\n    A --> B"
        let processed = prepareProductionContent(raw, fileExtension: "mmd")
        let expected = "```mermaid\ngraph TD\n    A --> B\n```"
        XCTAssertEqual(processed, expected,
                       "Wrapped .mmd output format must be exactly ```mermaid\\n<content>\\n```")
    }

    func testMmdWrapping_caseInsensitiveExtension() {
        let raw = "graph TD\n    A --> B"
        let processed = prepareProductionContent(raw, fileExtension: "MMD")
        XCTAssertTrue(processed.hasPrefix("```mermaid"),
                      "Wrapping must work for uppercase .MMD extension")
        XCTAssertEqual(prepareProductionContent(raw, fileExtension: "MMD", isSourceView: true), raw)
    }

    func testMmdWrapping_emptyContent() {
        let raw = ""
        let processed = prepareProductionContent(raw, fileExtension: "mmd")
        XCTAssertEqual(processed, "```mermaid\n\n```",
                       "Empty .mmd file must still produce a valid (empty) fenced block")
    }

    func testMmdWrapping_multiLineDiagram() throws {
        let url = fixturesURL.appendingPathComponent("test-mermaid-sequence.mmd")
        let raw = try String(contentsOf: url, encoding: .utf8)
        let processed = WebRendererHost.prepareRenderContent(raw, for: url, isSourceView: false)

        XCTAssertTrue(processed.hasPrefix("```mermaid\n"),
                      "Multi-line .mmd must start with ```mermaid")
        XCTAssertTrue(processed.hasSuffix("\n```"),
                      "Multi-line .mmd must end with newline ```")
        XCTAssertTrue(processed.contains("sequenceDiagram"),
                      "Wrapped content must contain the diagram type keyword")
        XCTAssertEqual(WebRendererHost.prepareRenderContent(raw, for: url, isSourceView: true), raw)
    }

    func testMmdWrapping_alwaysWrapsRawContent() {
        let raw = "graph TD\n    A --> B"
        let processed = prepareProductionContent(raw, fileExtension: "mmd")
        let fenceCount = processed.components(separatedBy: "```mermaid").count - 1
        XCTAssertEqual(fenceCount, 1,
                       "Raw .mmd content must be wrapped in exactly one ```mermaid fence")
    }

    // MARK: - Non-.mmd Files Must Not Be Wrapped

    func testNoWrapping_mdExtension() {
        let raw = "# Hello\n\nSome content"
        let processed = prepareProductionContent(raw, fileExtension: "md")
        XCTAssertEqual(processed, raw, ".md content must not be wrapped")
    }

    func testNoWrapping_mdwnExtension() {
        let raw = "# Wiki page\n\nContent"
        let processed = prepareProductionContent(raw, fileExtension: "mdwn")
        XCTAssertEqual(processed, raw, ".mdwn content must not be wrapped")
    }

    func testNoWrapping_livemdExtension() {
        let raw = "# Livebook\n\n```elixir\nIO.puts(\"hi\")\n```"
        let processed = prepareProductionContent(raw, fileExtension: "livemd")
        XCTAssertEqual(processed, raw, ".livemd content must not be wrapped")
    }

    func testNoWrapping_mdxExtension() {
        let raw = "# MDX\n\n<MyComponent />"
        let processed = prepareProductionContent(raw, fileExtension: "mdx")
        XCTAssertEqual(processed, raw, ".mdx content must not be wrapped")
    }

    func testNoWrapping_mdcExtension() {
        let raw = "# Rules\n\nCursor rules"
        let processed = prepareProductionContent(raw, fileExtension: "mdc")
        XCTAssertEqual(processed, raw, ".mdc content must not be wrapped")
    }

    func testNoWrapping_qmdExtension() {
        let raw = "---\ntitle: Quarto\n---\n\n# Hello"
        let processed = prepareProductionContent(raw, fileExtension: "qmd")
        XCTAssertEqual(processed, raw, ".qmd content must not be wrapped")
    }

    // MARK: - UTI Declaration Tests (Info.plist)

    private func projectRoot() -> URL {
        URL(fileURLWithPath: #file)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func parsePlistDictionary(data: Data) throws -> [String: Any] {
        let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try XCTUnwrap(obj as? [String: Any], "Info.plist root must be a dictionary")
    }

    private func loadPlistDictionary(relativePath: String) throws -> [String: Any] {
        let url = projectRoot().appendingPathComponent(relativePath)
        return try parsePlistDictionary(data: try Data(contentsOf: url))
    }

    private func appDocumentContentTypes(from plist: [String: Any]) throws -> Set<String> {
        let docTypes = try XCTUnwrap(plist["CFBundleDocumentTypes"] as? [[String: Any]],
                                     "App Info.plist must contain CFBundleDocumentTypes")
        var utis = Set<String>()
        for entry in docTypes {
            if let types = entry["LSItemContentTypes"] as? [String] {
                utis.formUnion(types)
            }
        }
        return utis
    }

    private func appExportedTypeMap(from plist: [String: Any]) throws -> [String: Set<String>] {
        let exported = try XCTUnwrap(plist["UTExportedTypeDeclarations"] as? [[String: Any]],
                                     "App Info.plist must contain UTExportedTypeDeclarations")
        var result: [String: Set<String>] = [:]
        for decl in exported {
            guard let id = decl["UTTypeIdentifier"] as? String else { continue }
            let tags = decl["UTTypeTagSpecification"] as? [String: Any]
            let exts = (tags?["public.filename-extension"] as? [String]) ?? []
            result[id, default: []].formUnion(exts)
        }
        return result
    }

    private func quickLookSupportedContentTypes(from plist: [String: Any]) throws -> Set<String> {
        let nsExt = try XCTUnwrap(plist["NSExtension"] as? [String: Any],
                                  "Extension Info.plist must contain NSExtension")
        let attrs = try XCTUnwrap(nsExt["NSExtensionAttributes"] as? [String: Any],
                                  "Extension Info.plist must contain NSExtensionAttributes")
        let types = try XCTUnwrap(attrs["QLSupportedContentTypes"] as? [String],
                                  "Extension Info.plist must contain QLSupportedContentTypes")
        return Set(types)
    }

    func testUTIDeclarations_appInfoPlistExists() {
        let plistURL = projectRoot().appendingPathComponent("Sources/Markdown/Info.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plistURL.path),
                      "Sources/Markdown/Info.plist must exist")
    }

    func testUTIDeclarations_extensionInfoPlistExists() {
        let plistURL = projectRoot().appendingPathComponent("Sources/MarkdownPreview/Info.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plistURL.path),
                      "Sources/MarkdownPreview/Info.plist must exist")
    }

    func testUTIDeclarations_appPlistContainsMmdUTI() throws {
        let plist = try loadPlistDictionary(relativePath: "Sources/Markdown/Info.plist")
        let docUTIs = try appDocumentContentTypes(from: plist)
        let exported = try appExportedTypeMap(from: plist)
        XCTAssertTrue(docUTIs.contains("com.fluxmarkdown.mmd"),
                      "App Info.plist CFBundleDocumentTypes must declare com.fluxmarkdown.mmd UTI")
        XCTAssertEqual(exported["com.fluxmarkdown.mmd"]?.contains("mmd"), true,
                       "App Info.plist UTExportedTypeDeclarations must map .mmd extension to com.fluxmarkdown.mmd")
    }

    func testUTIDeclarations_appPlistContainsLivemdUTI() throws {
        let plist = try loadPlistDictionary(relativePath: "Sources/Markdown/Info.plist")
        let docUTIs = try appDocumentContentTypes(from: plist)
        let exported = try appExportedTypeMap(from: plist)
        XCTAssertTrue(docUTIs.contains("com.fluxmarkdown.livemd"),
                      "App Info.plist CFBundleDocumentTypes must declare com.fluxmarkdown.livemd UTI")
        XCTAssertEqual(exported["com.fluxmarkdown.livemd"]?.contains("livemd"), true,
                       "App Info.plist UTExportedTypeDeclarations must map .livemd extension to com.fluxmarkdown.livemd")
    }

    func testUTIDeclarations_appPlistContainsMdcUTI() throws {
        let plist = try loadPlistDictionary(relativePath: "Sources/Markdown/Info.plist")
        let docUTIs = try appDocumentContentTypes(from: plist)
        let exported = try appExportedTypeMap(from: plist)
        XCTAssertTrue(docUTIs.contains("com.fluxmarkdown.mdc"),
                      "App Info.plist CFBundleDocumentTypes must declare com.fluxmarkdown.mdc UTI")
        XCTAssertEqual(exported["com.fluxmarkdown.mdc"]?.contains("mdc"), true,
                       "App Info.plist UTExportedTypeDeclarations must map .mdc extension to com.fluxmarkdown.mdc")
    }

    func testUTIDeclarations_appPlistContainsMdwnExtension() throws {
        let plist = try loadPlistDictionary(relativePath: "Sources/Markdown/Info.plist")
        let exported = try appExportedTypeMap(from: plist)
        XCTAssertEqual(exported["com.fluxmarkdown.mdwn"]?.contains("mdwn"), true,
                       "App Info.plist must export .mdwn extension under com.fluxmarkdown.mdwn")
    }

    func testUTIDeclarations_appPlistExportsMarkdownExtensions() throws {
        let plist = try loadPlistDictionary(relativePath: "Sources/Markdown/Info.plist")
        let exported = try appExportedTypeMap(from: plist)
        let exportedExtensions = ["markdown", "mdown", "mkd", "mkdn", "mkdown", "mdwn"]
        for ext in exportedExtensions {
            XCTAssertEqual(exported["com.fluxmarkdown.\(ext)"]?.contains(ext), true,
                           "App Info.plist must export UTI com.fluxmarkdown.\(ext) for .\(ext)")
        }
    }

    func testUTIDeclarations_extensionPlistContainsMmdUTI() throws {
        let plist = try loadPlistDictionary(relativePath: "Sources/MarkdownPreview/Info.plist")
        let extUTIs = try quickLookSupportedContentTypes(from: plist)
        XCTAssertTrue(extUTIs.contains("com.fluxmarkdown.mmd"),
                      "Extension Info.plist QLSupportedContentTypes must include com.fluxmarkdown.mmd")
    }

    func testUTIDeclarations_extensionPlistContainsLivemdUTI() throws {
        let plist = try loadPlistDictionary(relativePath: "Sources/MarkdownPreview/Info.plist")
        let extUTIs = try quickLookSupportedContentTypes(from: plist)
        XCTAssertTrue(extUTIs.contains("com.fluxmarkdown.livemd"),
                      "Extension Info.plist QLSupportedContentTypes must include com.fluxmarkdown.livemd")
    }

    func testUTIDeclarations_extensionPlistContainsMdcUTI() throws {
        let plist = try loadPlistDictionary(relativePath: "Sources/MarkdownPreview/Info.plist")
        let extUTIs = try quickLookSupportedContentTypes(from: plist)
        XCTAssertTrue(extUTIs.contains("com.fluxmarkdown.mdc"),
                      "Extension Info.plist QLSupportedContentTypes must include com.fluxmarkdown.mdc")
    }

    func testUTIDeclarations_extensionPlistContainsIAWriterMarkdownUTI() throws {
        let plist = try loadPlistDictionary(relativePath: "Sources/MarkdownPreview/Info.plist")
        let extUTIs = try quickLookSupportedContentTypes(from: plist)
        XCTAssertTrue(extUTIs.contains("net.ia.markdown"),
                      "Extension Info.plist QLSupportedContentTypes must include iA Writer's net.ia.markdown UTI")
    }

    func testUTIDeclarations_bothPlistsDeclareSameUTIs() throws {
        let appPlist = try loadPlistDictionary(relativePath: "Sources/Markdown/Info.plist")
        let extPlist = try loadPlistDictionary(relativePath: "Sources/MarkdownPreview/Info.plist")
        let appUTIs = try appDocumentContentTypes(from: appPlist)
        let extUTIs = try quickLookSupportedContentTypes(from: extPlist)

        let requiredUTIs: Set<String> = [
            "net.daringfireball.markdown",
            "public.markdown",
            "net.ia.markdown",
            "com.fluxmarkdown.mdx",
            "com.fluxmarkdown.rmd",
            "com.fluxmarkdown.qmd",
            "com.fluxmarkdown.mdoc",
            "com.fluxmarkdown.mmd",
            "com.fluxmarkdown.livemd",
            "com.fluxmarkdown.mdc",
            "com.fluxmarkdown.markdown",
            "com.fluxmarkdown.mdown",
            "com.fluxmarkdown.mkd",
            "com.fluxmarkdown.mkdn",
            "com.fluxmarkdown.mkdown",
            "com.fluxmarkdown.mdwn",
            "public.tab-separated-values-text",
        ]
        XCTAssertEqual(appUTIs, extUTIs,
                       "App CFBundleDocumentTypes union and Quick Look QLSupportedContentTypes must match exactly")
        XCTAssertTrue(requiredUTIs.isSubset(of: appUTIs),
                      "App Info.plist missing required UTIs: \(requiredUTIs.subtracting(appUTIs))")
        XCTAssertTrue(requiredUTIs.isSubset(of: extUTIs),
                      "Extension Info.plist missing required UTIs: \(requiredUTIs.subtracting(extUTIs))")

        // T-F21 negative control: commenting out <string>com.fluxmarkdown.mmd</string> in XML while
        // keeping its literal text MUST drop the parsed QLSupportedContentTypes entry!
        let extXML = try String(contentsOf: projectRoot().appendingPathComponent("Sources/MarkdownPreview/Info.plist"), encoding: .utf8)
        let targetElement = "<string>com.fluxmarkdown.mmd</string>"
        XCTAssertTrue(extXML.contains(targetElement))
        let commentedXML = extXML.replacingOccurrences(of: targetElement, with: "<!-- \(targetElement) -->")
        XCTAssertTrue(commentedXML.contains("com.fluxmarkdown.mmd"), "Raw string check would still pass on commented XML")
        let parsedCommented = try parsePlistDictionary(data: Data(commentedXML.utf8))
        let commentedUTIs = try quickLookSupportedContentTypes(from: parsedCommented)
        XCTAssertEqual(commentedUTIs.count, extUTIs.count - 1)
        XCTAssertFalse(commentedUTIs.contains("com.fluxmarkdown.mmd"),
                       "T-F21: Deserialized plist check must reject commented-out com.fluxmarkdown.mmd")
    }

    // MARK: - Supported Extension Enumeration Test

    func testAllSupportedExtensions_fixtureFilesAreReadable() {
        let supportedExtensions: [(filename: String, ext: String)] = [
            ("test-mermaid.mmd",          "mmd"),
            ("test.livemd",               "livemd"),
            ("test.mdc",                  "mdc"),
            ("test.mdwn",                 "mdwn"),
            ("test.markdown",             "markdown"),
            ("test.mdown",                "mdown"),
            ("test.mkd",                  "mkd"),
            ("test.mkdn",                 "mkdn"),
            ("test.mkdown",               "mkdown"),
            ("feature-validation.md",     "md"),
            ("test.tsv",                   "tsv"),
        ]

        for entry in supportedExtensions {
            let url = fixturesURL.appendingPathComponent(entry.filename)
            guard FileManager.default.fileExists(atPath: url.path) else {
                XCTFail("Fixture missing: \(entry.filename)")
                continue
            }
            do {
                let content = try String(contentsOf: url, encoding: .utf8)
                XCTAssertFalse(content.isEmpty,
                               "Fixture \(entry.filename) must not be empty")
            } catch {
                XCTFail("Cannot read fixture \(entry.filename): \(error)")
            }
        }
    }

    func testMmdFixtures_allProduceValidWrappedOutput() throws {
        let mmdFiles = ["test-mermaid.mmd", "test-mermaid-sequence.mmd", "test-mermaid-gantt.mmd"]

        for filename in mmdFiles {
            let url = fixturesURL.appendingPathComponent(filename)
            let raw = try String(contentsOf: url, encoding: .utf8)
            let processed = WebRendererHost.prepareRenderContent(raw, for: url, isSourceView: false)
            XCTAssertEqual(WebRendererHost.prepareRenderContent(raw, for: url, isSourceView: true), raw)

            XCTAssertTrue(processed.hasPrefix("```mermaid\n"),
                          "\(filename): wrapped output must start with ```mermaid\\n")
            XCTAssertTrue(processed.hasSuffix("\n```"),
                          "\(filename): wrapped output must end with \\n```")
            XCTAssertGreaterThan(processed.count, raw.count,
                                 "\(filename): wrapped output must be longer than raw content")
        }
    }
}


extension FileExtensionTests {
    func testTSVUsesSystemTypeWithoutClaimingEditorOwnership() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Sources/Markdown/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let types = try XCTUnwrap(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        let tsv = types.filter { ($0["LSItemContentTypes"] as? [String])?.contains("public.tab-separated-values-text") == true }
        XCTAssertEqual(tsv.count, 1)
        XCTAssertEqual(tsv.first?["LSHandlerRank"] as? String, "Alternate")
        XCTAssertEqual(tsv.first?["CFBundleTypeRole"] as? String, "Viewer")
    }
}
