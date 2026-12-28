import XCTest
import UniformTypeIdentifiers

final class DocumentTextDecoderTests: XCTestCase {
    private var isolation: TestEnvironmentIsolationGuard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        isolation = try TestEnvironmentIsolationGuard(label: "doc-decoder")
    }

    override func tearDown() {
        isolation?.tearDown()
        isolation = nil
        super.tearDown()
    }

    private func cfEncoding(_ encoding: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
    }

    private func assertEncodingError<T>(_ expression: @autoclosure () throws -> T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            if let failure = error as? DocumentReadFailure {
                XCTAssertEqual(failure.incident.kind, .fileRead, file: file, line: line)
                XCTAssertEqual(failure.incident.reason, .invalidInput, file: file, line: line)
                XCTAssertEqual(failure.incident.codes.first?.domain, NSCocoaErrorDomain, file: file, line: line)
                XCTAssertEqual(failure.incident.codes.first?.code, CocoaError.fileReadInapplicableStringEncoding.rawValue, file: file, line: line)
                return
            }
            let ns = error as NSError
            XCTAssertEqual(ns.domain, NSCocoaErrorDomain, file: file, line: line)
            XCTAssertEqual(ns.code, CocoaError.fileReadInapplicableStringEncoding.rawValue, file: file, line: line)
        }
    }

    // MARK: - Unicode BOMs (UTF-8, UTF-16, UTF-32)

    func testUTF8WithBOMStripsBOMAndRejectsMalformedUTF8AfterBOM() throws {
        let withBOM = Data([0xEF, 0xBB, 0xBF]) + Data("---\ntitle: Hi\n---\n\n# Heading 世界\n".utf8)
        let decoded = try DocumentTextDecoder.decode(withBOM)
        XCTAssertEqual(decoded.encoding, .utf8)
        XCTAssertTrue(decoded.hasBOM)
        XCTAssertTrue(decoded.text.hasPrefix("---\ntitle: Hi\n---"), "Leading UTF-8 BOM must not break YAML frontmatter")

        let bomOnly = try DocumentTextDecoder.decode(Data([0xEF, 0xBB, 0xBF]))
        XCTAssertEqual(bomOnly.text, "")
        XCTAssertTrue(bomOnly.hasBOM)

        // Explicit UTF-8 BOM followed by invalid UTF-8 must NOT fall back to Windows-1252 mojibake ("ï»¿é").
        let invalidAfterBOM = Data([0xEF, 0xBB, 0xBF, 0xE9])
        assertEncodingError(try DocumentTextDecoder.decode(invalidAfterBOM))
    }

    func testUTF16AndUTF32WithBOMDecodeCleanlyAndHandleTruncationBoundaries() throws {
        let source = "# Title 世界 😀\n\nBody text.\n"

        let utf16LE = Data([0xFF, 0xFE]) + source.data(using: .utf16LittleEndian)!
        let d16LE = try DocumentTextDecoder.decode(utf16LE)
        XCTAssertEqual(d16LE.text, source)
        XCTAssertEqual(d16LE.encoding, .utf16LittleEndian)
        XCTAssertTrue(d16LE.hasBOM)

        let utf16BE = Data([0xFE, 0xFF]) + source.data(using: .utf16BigEndian)!
        let d16BE = try DocumentTextDecoder.decode(utf16BE)
        XCTAssertEqual(d16BE.text, source)
        XCTAssertEqual(d16BE.encoding, .utf16BigEndian)
        XCTAssertTrue(d16BE.hasBOM)

        // UTF-32 LE BOM (FF FE 00 00) must take priority over UTF-16 LE BOM (FF FE).
        let utf32LE = Data([0xFF, 0xFE, 0x00, 0x00]) + source.data(using: .utf32LittleEndian)!
        let d32LE = try DocumentTextDecoder.decode(utf32LE)
        XCTAssertEqual(d32LE.text, source)
        XCTAssertEqual(d32LE.encoding, .utf32LittleEndian)
        XCTAssertTrue(d32LE.hasBOM)

        let utf32BE = Data([0x00, 0x00, 0xFE, 0xFF]) + source.data(using: .utf32BigEndian)!
        let d32BE = try DocumentTextDecoder.decode(utf32BE)
        XCTAssertEqual(d32BE.text, source)
        XCTAssertEqual(d32BE.encoding, .utf32BigEndian)
        XCTAssertTrue(d32BE.hasBOM)

        // BOM-only empty files
        XCTAssertEqual(try DocumentTextDecoder.decode(Data([0xFF, 0xFE])).text, "")
        XCTAssertEqual(try DocumentTextDecoder.decode(Data([0xFE, 0xFF])).text, "")
        XCTAssertEqual(try DocumentTextDecoder.decode(Data([0xFF, 0xFE, 0x00, 0x00])).text, "")
        XCTAssertEqual(try DocumentTextDecoder.decode(Data([0x00, 0x00, 0xFE, 0xFF])).text, "")

        // Truncated UTF-16 cut at odd byte or mid-surrogate pair succeeds when truncated=true, fails when truncated=false.
        let emojiUTF16 = Data([0xFF, 0xFE]) + "Hi😀".data(using: .utf16LittleEndian)!
        XCTAssertEqual(try DocumentTextDecoder.decode(emojiUTF16.dropLast(1), truncated: true).text, "Hi")
        XCTAssertEqual(try DocumentTextDecoder.decode(emojiUTF16.dropLast(2), truncated: true).text, "Hi")
        assertEncodingError(try DocumentTextDecoder.decode(emojiUTF16.dropLast(1), truncated: false))
        assertEncodingError(try DocumentTextDecoder.decode(emojiUTF16.dropLast(2), truncated: false))

        // Truncated UTF-32 cut mid-4-byte scalar succeeds when truncated=true, fails when truncated=false.
        let cut32 = Data([0xFF, 0xFE, 0x00, 0x00]) + "Hi😀".data(using: .utf32LittleEndian)!.dropLast(2)
        XCTAssertEqual(try DocumentTextDecoder.decode(cut32, truncated: true).text, "Hi")
        assertEncodingError(try DocumentTextDecoder.decode(cut32, truncated: false))

        // Malformed UTF-16 unpaired surrogate in interior must fail.
        assertEncodingError(try DocumentTextDecoder.decode(Data([0xFF, 0xFE, 0x00, 0xD8, 0x41, 0x00])))
    }

    func testBOMlessUTF16DecodesCleanlyWhileRejectingBinaryNULFiles() throws {
        let english = "# Hello World\n\nParagraph text.\n"
        let mixedCJK = "# 标题\n\n这是中文 Markdown。\n"

        for sample in [english, mixedCJK] {
            let le = try DocumentTextDecoder.decode(sample.data(using: .utf16LittleEndian)!)
            XCTAssertEqual(le.text, sample)
            XCTAssertEqual(le.encoding, .utf16LittleEndian)
            XCTAssertFalse(le.hasBOM)

            let be = try DocumentTextDecoder.decode(sample.data(using: .utf16BigEndian)!)
            XCTAssertEqual(be.text, sample)
            XCTAssertEqual(be.encoding, .utf16BigEndian)
            XCTAssertFalse(be.hasBOM)
        }

        // AppleDouble and PNG headers with NULs must never decode as BOM-less UTF-16.
        let appleDouble = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00, 0x4D, 0x61, 0x63, 0x20, 0x4F, 0x53, 0x20, 0x58, 0xFF, 0x00])
        assertEncodingError(try DocumentTextDecoder.decode(appleDouble))

        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        assertEncodingError(try DocumentTextDecoder.decode(png))
    }

    // MARK: - Legacy Text Encodings (Western, CJK, Cyrillic)

    func testCommonLegacyEncodingsDecodeAccurately() throws {
        let cases: [(String, String.Encoding)] = [
            ("It\u{2019}s a \u{201C}test\u{201D} \u{2014} caf\u{00E9} \u{00A9} 2026.\n", .windowsCP1252),
            ("# Über die Größe\n\nStraße, Äpfel, Öl, Übung — „Hallo“.\n", .windowsCP1252),
            ("# Español\n\n¿Cómo estás? ¡Niño, año, corazón!\n", .windowsCP1252),
            ("# Français\n\nŒuvre d\u{2019}art : « être ou ne pas être ».\n", .windowsCP1252),
            ("Name\tCity\tPrice\r\nCaf\u{00E9}\tM\u{00FC}nchen\t\u{20AC}12.50\r\n", .windowsCP1252),
            ("# 项目说明\n\n这是一个用 GBK/GB18030 编码保存的 Markdown 文件。\n", cfEncoding(.GB_18030_2000)),
            ("# 标题\n", cfEncoding(.GB_18030_2000)),
            ("姓名\t城市\t备注\r\n张三\t北京\t测试数据\r\n", cfEncoding(.GB_18030_2000)),
            ("# 繁體中文標題\n\n這是一段繁體中文文件。\n", cfEncoding(.big5)),
            ("# 日本語タイトル\n\nこれは日本語のMarkdownファイルです。\n", .shiftJIS),
            ("# 日本語タイトル\n\nこれは日本語のMarkdownファイルです。\n", .japaneseEUC),
            ("# 한국어 제목\n\n이것은 한국어 문서입니다。\n", cfEncoding(.EUC_KR)),
            ("# Привет мир\n\nЭто документ на русском языке.\n", .windowsCP1251),
        ]

        for (expected, encoding) in cases {
            let encoded = try XCTUnwrap(expected.data(using: encoding))
            let decoded = try DocumentTextDecoder.decode(encoded)
            XCTAssertEqual(decoded.text, expected, "Failed to decode \(String.localizedName(of: encoding))")
            XCTAssertNotEqual(decoded.encoding, .utf8)
        }
    }

    func testLargeASCIIPrefixFollowedByLateNonASCIIAndNoTrailingNewlineDecodesCleanly() throws {
        // Non-ASCII appears AFTER the 64 KiB sample window, with a newline BEFORE it and NO newline AFTER it.
        let prefix = String(repeating: "line of plain ascii markdown text\n", count: 2500) // ~85 KiB
        let suffix = "末尾中文测试内容没有换行"
        let full = prefix + suffix
        let gbData = try XCTUnwrap(full.data(using: cfEncoding(.GB_18030_2000)))
        let decoded = try DocumentTextDecoder.decode(gbData)
        XCTAssertEqual(decoded.text, full)
    }

    func testTruncatedGB18030MidCharacterPrefixDecodesCleanly() throws {
        let text = "# 标题\n" + String(repeating: "中文", count: 50)
        let data = try XCTUnwrap(text.data(using: cfEncoding(.GB_18030_2000)))
        let cut = data.dropLast(1) // Cuts the final 2-byte character ("文") in half, leaving "中" intact
        let decoded = try DocumentTextDecoder.decode(cut, truncated: true)
        XCTAssertEqual(decoded.text, "# 标题\n" + String(repeating: "中文", count: 49) + "中")
        assertEncodingError(try DocumentTextDecoder.decode(cut, truncated: false))

        // 4-byte GB18030 character ("😀") cut after 1, 2, or 3 bytes
        let emojiText = "# 标题\n" + String(repeating: "中文", count: 20) + "😀"
        let emojiData = try XCTUnwrap(emojiText.data(using: cfEncoding(.GB_18030_2000)))
        for drop in 1...3 {
            let cutEmoji = emojiData.dropLast(drop)
            XCTAssertEqual(try DocumentTextDecoder.decode(cutEmoji, truncated: true).text,
                           "# 标题\n" + String(repeating: "中文", count: 20), "drop \(drop)")
            assertEncodingError(try DocumentTextDecoder.decode(cutEmoji, truncated: false))
        }
    }

    // MARK: - Zero-Mojibake & Binary Rejection

    func testCorruptedUTF8AndBinaryDataAreRejectedInsteadOfProducingMojibake() {
        let corruptUTF8Accented = Data("# Café\n\nRésumé and naïve. Caf".utf8) + Data([0xE9]) + Data(".\n".utf8)
        assertEncodingError(try DocumentTextDecoder.decode(corruptUTF8Accented))

        let corruptUTF8Chinese = Data("# 中文测试\n\n".utf8) + Data([0xE9]) + Data("\n".utf8)
        assertEncodingError(try DocumentTextDecoder.decode(corruptUTF8Chinese))

        let corruptUTF8FF = Data("# 中文文档\n\n正常内容".utf8) + Data([0xFF]) + Data("\n继续。\n".utf8)
        assertEncodingError(try DocumentTextDecoder.decode(corruptUTF8FF))

        let truncatedUTF8WhenNotTruncated = Data("hello ".utf8) + Data([0xE4, 0xB8])
        assertEncodingError(try DocumentTextDecoder.decode(truncatedUTF8WhenNotTruncated, truncated: false))

        assertEncodingError(try DocumentTextDecoder.decode(Data([0xFF])))
        assertEncodingError(try DocumentTextDecoder.decode(Data([0xFF, 0x61])))
        assertEncodingError(try DocumentTextDecoder.decode(Data("ok\n\n".utf8) + Data([0x61, 0xFF, 0x62, 0x0A])))

        let randomBinary = Data((0..<256).map { UInt8(($0 * 73 + 19) % 256) })
        assertEncodingError(try DocumentTextDecoder.decode(randomBinary))
    }

    // MARK: - Document, PreviewFileReader & Follow Integration

    func testMarkdownDocumentLoadsNonUTF8AndPreservesOriginalBytesOnSave() throws {
        let source = "# 标题\n\nHello 世界 😀\n"
        let utf16Data = Data([0xFF, 0xFE]) + source.data(using: .utf16LittleEndian)!
        let wrapper = FileWrapper(regularFileWithContents: utf16Data)
        wrapper.preferredFilename = "notes.md"

        let loaded = try MarkdownDocument.load(from: wrapper, contentType: .plainText)
        XCTAssertEqual(loaded.text, source)
        XCTAssertFalse(loaded.isTruncated)
        XCTAssertEqual(loaded.originalData, utf16Data, "Non-UTF-8 files must preserve their original bytes")

        // Also test Excel UTF-16 LE TSV
        let tsvSource = "Name\tCity\r\nCafé\t北京\r\n"
        let tsvData = Data([0xFF, 0xFE]) + tsvSource.data(using: .utf16LittleEndian)!
        let tsvWrapper = FileWrapper(regularFileWithContents: tsvData)
        tsvWrapper.preferredFilename = "export.tsv"

        let loadedTSV = try MarkdownDocument.load(from: tsvWrapper, contentType: .tabSeparatedText)
        XCTAssertEqual(loadedTSV.text, tsvSource)
        XCTAssertEqual(loadedTSV.originalData, tsvData)
    }

    func testPreviewFileReaderAndTailWindowSupportUTF16AndGB18030() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("EncodingReader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // UTF-16 LE file larger than the tail window
        let utf16URL = dir.appendingPathComponent("stream-utf16.md")
        let utf16Lines = (0..<40).map { "Line \($0): Hello 世界\n" }.joined()
        let utf16Bytes = Data([0xFF, 0xFE]) + utf16Lines.data(using: .utf16LittleEndian)!
        try utf16Bytes.write(to: utf16URL)

        let headSnapshot = try PreviewFileReader.read(utf16URL)
        XCTAssertEqual(headSnapshot.content, utf16Lines)
        XCTAssertFalse(headSnapshot.isTruncated)

        let tailSnapshot = try PreviewFileReader.readTail(utf16URL, window: 200)
        XCTAssertTrue(tailSnapshot.content.hasSuffix("Line 39: Hello 世界\n"), "Tail was: \(tailSnapshot.content)")
        XCTAssertTrue(tailSnapshot.startByte > 0)

        // GB18030 file larger than the tail window
        let gbURL = dir.appendingPathComponent("stream-gb.md")
        let gbLines = (0..<40).map { "第 \($0) 行：中文测试内容。\n\n" }.joined()
        let gbBytes = try XCTUnwrap(gbLines.data(using: cfEncoding(.GB_18030_2000)))
        try gbBytes.write(to: gbURL)

        let gbHead = try PreviewFileReader.read(gbURL)
        XCTAssertEqual(gbHead.content, gbLines)
        let gbTail = try PreviewFileReader.readTail(gbURL, window: 200)
        XCTAssertTrue(gbTail.content.hasSuffix("第 39 行：中文测试内容。\n\n"))
    }

    // MARK: - Error Guidance, Recovery & Localization for 261

    func testEncodingFailurePreserves261CodeProvidesSpecificGuidanceAndOffersExternalEditorRecovery() throws {
        let failure = DocumentReadFailure(kind: .fileRead, error: CocoaError(.fileReadInapplicableStringEncoding), reason: .invalidInput)
        XCTAssertEqual(failure.errorCode, CocoaError.fileReadInapplicableStringEncoding.rawValue)
        XCTAssertEqual(failure.incident.guidance, ErrorIncident.unsupportedEncodingGuidance)
        XCTAssertNotEqual(failure.incident.guidance, FailureKind.fileRead.guidance)

        let targetURL = URL(fileURLWithPath: "/tmp/non-utf8.md")
        let withURL = DocumentOpenSupport.recoveryAction(for: failure.incident, targetURL: targetURL, chooseAnotherFile: {})
        XCTAssertEqual(withURL.title, "Open in External Editor")

        let withoutURL = DocumentOpenSupport.recoveryAction(for: failure.incident, targetURL: nil, chooseAnotherFile: {})
        XCTAssertEqual(withoutURL.title, "Choose Another File")

        // Verify translations in all 6 languages across both bundles
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for target in ["Markdown", "MarkdownPreview"] {
            for language in ["en", "zh-Hans", "de", "fr", "es", "ar"] {
                let data = try Data(contentsOf: root.appendingPathComponent("Sources/\(target)/\(language).lproj/Localizable.strings"))
                let strings = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
                XCTAssertNotNil(strings[ErrorIncident.unsupportedEncodingGuidance],
                                "Missing encoding guidance localization in \(target)/\(language)")
            }
        }
    }

    // MARK: - Wave 1 Regressions (Q6, Q7, Q8, Q10)

    func testUTF8FastPathsRejectBinaryControlBytesAndImpossibleIncompleteUTF8() {
        // NUL bytes and UTF-8 BOM + binary controls must be rejected.
        assertEncodingError(try DocumentTextDecoder.decode(Data([0x00, 0x00, 0x00, 0x00])))
        assertEncodingError(try DocumentTextDecoder.decode(Data([0xEF, 0xBB, 0xBF, 0x00, 0x01])))
        assertEncodingError(try DocumentTextDecoder.decode(Data([0x41, 0x00, 0x42]), truncated: true))

        // Overlong E0 80, surrogate ED A0, and out-of-range F4 BF cannot complete as valid UTF-8.
        XCTAssertNil(DocumentTextDecoder.completeUTF8Prefix(Data([0x41, 0xE0, 0x80])))
        XCTAssertNil(DocumentTextDecoder.completeUTF8Prefix(Data([0x41, 0xED, 0xA0])))
        XCTAssertNil(DocumentTextDecoder.completeUTF8Prefix(Data([0x41, 0xF0, 0x80])))
        XCTAssertNil(DocumentTextDecoder.completeUTF8Prefix(Data([0x41, 0xF4, 0xBF])))
        assertEncodingError(try DocumentTextDecoder.decode(Data([0xEF, 0xBB, 0xBF, 0x41, 0xE0, 0x80]), truncated: true))
        assertEncodingError(try DocumentTextDecoder.decode(Data([0xEF, 0xBB, 0xBF, 0x41, 0xED, 0xA0]), truncated: true))
        assertEncodingError(try DocumentTextDecoder.decode(Data([0xEF, 0xBB, 0xBF, 0x41, 0xF0, 0x80]), truncated: true))
        assertEncodingError(try DocumentTextDecoder.decode(Data([0xEF, 0xBB, 0xBF, 0x41, 0xF4, 0xBF]), truncated: true))

        // Valid incomplete UTF-8 sequences still succeed when truncated=true.
        XCTAssertEqual(DocumentTextDecoder.completeUTF8Prefix(Data([0x41, 0xE4, 0xB8])), "A")
        XCTAssertEqual(DocumentTextDecoder.completeUTF8Prefix(Data([0x41, 0xF0, 0x9F])), "A")
        XCTAssertEqual(try DocumentTextDecoder.decode(Data([0x41, 0xE4, 0xB8]), truncated: true).text, "A")
        XCTAssertEqual(try DocumentTextDecoder.decode(Data([0x41, 0xF0, 0x9F]), truncated: true).text, "A")
    }

    func testFixedWidthUTFTailPreservesExactLineBoundaryAndComputesStartLine() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FixedWidthTail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // UTF-16 LE with BOM: "A\nB\nC\n" -> B\nC\n is 8 bytes; window=8 puts cut right after "A\n".
        let text = "A\nB\nC\n"
        for (name, bom, encoding, unit) in [
            ("utf16le.md", Data([0xFF, 0xFE]), String.Encoding.utf16LittleEndian, 2),
            ("utf16be.md", Data([0xFE, 0xFF]), String.Encoding.utf16BigEndian, 2),
            ("utf32le.md", Data([0xFF, 0xFE, 0x00, 0x00]), String.Encoding.utf32LittleEndian, 4),
            ("utf32be.md", Data([0x00, 0x00, 0xFE, 0xFF]), String.Encoding.utf32BigEndian, 4),
        ] {
            let fileURL = dir.appendingPathComponent(name)
            let payload = try XCTUnwrap(text.data(using: encoding))
            try (bom + payload).write(to: fileURL)

            let exactWindow = 4 * unit // exact size of "B\nC\n"
            let snap = try PreviewFileReader.readTail(fileURL, window: exactWindow)
            XCTAssertEqual(snap.content, "B\nC\n", "\(name) must not skip B\\n when cut lands on exact line boundary")
            XCTAssertEqual(snap.startLine, 1, "\(name) must compute exact preceding line count")
        }
    }

    func testLegacyTailPreservesWindows1252AndMultibyteEncodingWithoutUTF8Truncation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LegacyTail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Windows-1252 file whose tail ends in "Café" (trailing 0xE9 must NOT be dropped as incomplete UTF-8).
        let cp1252URL = dir.appendingPathComponent("western.md")
        let cp1252Text = String(repeating: "Caf\u{00E9} menu\n\n", count: 20) + "Caf\u{00E9}"
        let cp1252Data = try XCTUnwrap(cp1252Text.data(using: .windowsCP1252))
        try cp1252Data.write(to: cp1252URL)

        let cpTail = try PreviewFileReader.readTail(cp1252URL, window: 6)
        XCTAssertEqual(cpTail.content, "Caf\u{00E9}", "Windows-1252 tail must retain trailing 0xE9 instead of truncating to Caf")

        // Shift-JIS single long line with no nearby newline cut mid-line.
        let sjisURL = dir.appendingPathComponent("sjis.md")
        let sjisText = "日本語\n" + String(repeating: "あいうえお", count: 40)
        let sjisData = try XCTUnwrap(sjisText.data(using: .shiftJIS))
        try sjisData.write(to: sjisURL)
        let sjisTail = try PreviewFileReader.readTail(sjisURL, window: 31)
        XCTAssertTrue(sjisTail.content.hasSuffix("あいうえお"))
    }

    func testPreviewFileReaderKeepsStandaloneMermaidSourceUnwrapped() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MermaidRaw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mmdURL = dir.appendingPathComponent("diagram.mmd")
        let raw = "graph TD\n  A --> B\n"
        try Data(raw.utf8).write(to: mmdURL)

        let head = try PreviewFileReader.read(mmdURL)
        let tail = try PreviewFileReader.readTail(mmdURL, window: 1024)
        XCTAssertEqual(head.content, raw, "Snapshot must retain raw disk text without synthetic mermaid fences")
        XCTAssertEqual(tail.content, raw)
        XCTAssertEqual(WebRendererHost.prepareRenderContent(head.content, for: mmdURL, isSourceView: false), "```mermaid\n\(raw)\n```")
        XCTAssertEqual(WebRendererHost.prepareRenderContent(head.content, for: mmdURL, isSourceView: true), raw)
    }
}
