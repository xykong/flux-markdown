import Foundation

/// Atomic 0o600 file writes without a 0o644→chmod TOCTOU window.
enum PrivateFileWriter {
    static func writeAtomic(_ data: Data, to url: URL, directoryPermissions: Int = 0o700) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: directoryPermissions])
        let tempURL = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var succeeded = false
        defer {
            Darwin.close(fd)
            if !succeeded { try? FileManager.default.removeItem(at: tempURL) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += n
            }
        }
        guard Darwin.rename(tempURL.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        succeeded = true
    }
}

/// Safe multi-encoding text decoder for Markdown, plain text, and TSV documents.
/// Supports UTF-8 (with or without BOM), UTF-16/UTF-32 (with BOM and conservative BOM-less UTF-16),
/// and common legacy text encodings (GB18030, Big5, Shift-JIS, EUC-JP, EUC-KR, Windows-1252, Windows-1251),
/// while strictly rejecting binary files, corrupted/truncated UTF-8, and mojibake fallbacks.
enum DocumentTextDecoder {
    struct Decoded {
        let text: String
        let encoding: String.Encoding
        let hasBOM: Bool
    }

    struct FixedWidthUTFInfo {
        let encoding: String.Encoding
        let bomLength: Int
        let unitBytes: Int
    }

    private static func cfEncoding(_ encoding: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue)))
    }

    private static let gb18030 = cfEncoding(.GB_18030_2000)
    private static let big5 = cfEncoding(.big5)
    private static let eucKR = cfEncoding(.EUC_KR)

    private static let legacyCandidates: [String.Encoding] = [
        gb18030,
        big5,
        .shiftJIS,
        .japaneseEUC,
        eucKR,
        .windowsCP1252,
        .windowsCP1251,
    ]

    /// Detects fixed-width UTF-16/UTF-32 from a file header (BOM or conservative BOM-less UTF-16).
    static func detectFixedWidthUTF(_ header: Data) -> FixedWidthUTFInfo? {
        if header.count >= 4 {
            let b0 = header[header.startIndex], b1 = header[header.startIndex + 1],
                b2 = header[header.startIndex + 2], b3 = header[header.startIndex + 3]
            if b0 == 0x00 && b1 == 0x00 && b2 == 0xFE && b3 == 0xFF {
                return FixedWidthUTFInfo(encoding: .utf32BigEndian, bomLength: 4, unitBytes: 4)
            }
            if b0 == 0xFF && b1 == 0xFE && b2 == 0x00 && b3 == 0x00 {
                return FixedWidthUTFInfo(encoding: .utf32LittleEndian, bomLength: 4, unitBytes: 4)
            }
        }
        if header.count >= 2 {
            let b0 = header[header.startIndex], b1 = header[header.startIndex + 1]
            if b0 == 0xFE && b1 == 0xFF {
                return FixedWidthUTFInfo(encoding: .utf16BigEndian, bomLength: 2, unitBytes: 2)
            }
            if b0 == 0xFF && b1 == 0xFE {
                return FixedWidthUTFInfo(encoding: .utf16LittleEndian, bomLength: 2, unitBytes: 2)
            }
        }
        if let bomless = detectBOMlessUTF16Encoding(header) {
            return FixedWidthUTFInfo(encoding: bomless, bomLength: 0, unitBytes: 2)
        }
        return nil
    }

    static func decodeFixedWidthUTF(_ payload: Data, encoding: String.Encoding, truncated: Bool) throws -> String {
        switch encoding {
        case .utf16LittleEndian, .utf16BigEndian:
            return try decodeUTF16(payload, encoding: encoding, truncated: truncated)
        case .utf32LittleEndian, .utf32BigEndian:
            return try decodeUTF32(payload, encoding: encoding, truncated: truncated)
        default:
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
    }

    static func decode(_ data: Data, truncated: Bool = false) throws -> Decoded {
        if data.isEmpty {
            return Decoded(text: "", encoding: .utf8, hasBOM: false)
        }

        // 1. Check 4-byte Unicode BOMs before 2-byte BOMs (UTF-32 LE starts with FF FE 00 00).
        if data.count >= 4 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1],
                b2 = data[data.startIndex + 2], b3 = data[data.startIndex + 3]
            if b0 == 0x00 && b1 == 0x00 && b2 == 0xFE && b3 == 0xFF {
                let text = try decodeUTF32(data.dropFirst(4), encoding: .utf32BigEndian, truncated: truncated)
                return Decoded(text: text, encoding: .utf32BigEndian, hasBOM: true)
            }
            if b0 == 0xFF && b1 == 0xFE && b2 == 0x00 && b3 == 0x00 {
                let text = try decodeUTF32(data.dropFirst(4), encoding: .utf32LittleEndian, truncated: truncated)
                return Decoded(text: text, encoding: .utf32LittleEndian, hasBOM: true)
            }
        }

        // 2. Check 3-byte UTF-8 BOM (EF BB BF). An explicit UTF-8 BOM must only decode as UTF-8.
        if data.count >= 3 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1], b2 = data[data.startIndex + 2]
            if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF {
                let payload = data.dropFirst(3)
                guard let text = truncated ? completeUTF8Prefix(payload) : String(data: payload, encoding: .utf8) else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                return Decoded(text: text, encoding: .utf8, hasBOM: true)
            }
        }

        // 3. Check 2-byte Unicode BOMs (UTF-16 BE / LE).
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
            if b0 == 0xFE && b1 == 0xFF {
                let text = try decodeUTF16(data.dropFirst(2), encoding: .utf16BigEndian, truncated: truncated)
                return Decoded(text: text, encoding: .utf16BigEndian, hasBOM: true)
            }
            if b0 == 0xFF && b1 == 0xFE {
                let text = try decodeUTF16(data.dropFirst(2), encoding: .utf16LittleEndian, truncated: truncated)
                return Decoded(text: text, encoding: .utf16LittleEndian, hasBOM: true)
            }
        }

        // 4. Conservative BOM-less UTF-16 LE / BE check before UTF-8 so NUL-interleaved ASCII
        //    is not misread as UTF-8 containing embedded NUL bytes.
        if let bomless = detectBOMlessUTF16Encoding(data),
           let text = try? decodeUTF16(data, encoding: bomless, truncated: truncated) {
            return Decoded(text: text, encoding: bomless, hasBOM: false)
        }

        // 5. Fast path: strict UTF-8 (covers ASCII and UTF-8 without BOM).
        if let text = truncated ? completeUTF8Prefix(data) : String(data: data, encoding: .utf8) {
            return Decoded(text: text, encoding: .utf8, hasBOM: false)
        }

        // 6. Single zero-allocation scan for binary bytes, first non-ASCII offset, 0xFF sentinel, and UTF-8 stats.
        let scan = scanBytes(data)
        guard !scan.hasBinaryControlByte else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }

        // 7. Detect legacy text encoding on a bounded sample starting near the first non-ASCII byte.
        let sample = detectionSample(from: data, firstHighOffset: scan.firstHighOffset, truncated: truncated)
        let options: [StringEncodingDetectionOptionsKey: Any] = [
            .suggestedEncodingsKey: legacyCandidates.map(\.rawValue),
            .useOnlySuggestedEncodingsKey: true,
            .allowLossyKey: false,
        ]
        var converted: NSString?
        var usedLossy: ObjCBool = false
        let rawEncoding = NSString.stringEncoding(
            for: sample,
            encodingOptions: options,
            convertedString: &converted,
            usedLossyConversion: &usedLossy
        )
        guard rawEncoding != 0, !usedLossy.boolValue else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let detected = String.Encoding(rawValue: rawEncoding)

        // 8. Guard single-byte encodings against corrupted/truncated UTF-8 and bare 0xFF sentinels.
        if detected == .windowsCP1252 || detected == .windowsCP1251 {
            if isLikelyCorruptedUTF8(scan, truncated: truncated) || scan.onlyFFHighBytes {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
        }

        guard let text = decodeStrict(data, encoding: detected, truncated: truncated) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }

        if detected == .windowsCP1251 && !looksLikeCyrillicText(text) {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }

        return Decoded(text: text, encoding: detected, hasBOM: false)
    }

    private static func decodeUTF16(_ payload: Data, encoding: String.Encoding, truncated: Bool) throws -> String {
        var slice = payload
        if truncated {
            if slice.count % 2 != 0 { slice = slice.dropLast(1) }
            if slice.count >= 2 {
                let lastUnit = utf16Unit(in: slice, at: slice.endIndex - 2, bigEndian: encoding == .utf16BigEndian)
                if (0xD800...0xDBFF).contains(lastUnit) {
                    slice = slice.dropLast(2)
                }
            }
        } else if slice.count % 2 != 0 {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        guard let text = String(data: slice, encoding: encoding),
              !text.unicodeScalars.contains(where: isBinaryScalar) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }

    private static func decodeUTF32(_ payload: Data, encoding: String.Encoding, truncated: Bool) throws -> String {
        var slice = payload
        let remainder = slice.count % 4
        if remainder != 0 {
            guard truncated else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            slice = slice.dropLast(remainder)
        }
        guard let text = String(data: slice, encoding: encoding),
              !text.unicodeScalars.contains(where: isBinaryScalar) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }

    fileprivate static func utf16Unit(in data: Data, at index: Data.Index, bigEndian: Bool) -> UInt16 {
        let a = UInt16(data[index])
        let b = UInt16(data[index + 1])
        return bigEndian ? (a << 8) | b : (b << 8) | a
    }

    fileprivate static func utf32Scalar(in data: Data, at index: Data.Index, bigEndian: Bool) -> UInt32 {
        let b0 = UInt32(data[index]), b1 = UInt32(data[index + 1]),
            b2 = UInt32(data[index + 2]), b3 = UInt32(data[index + 3])
        return bigEndian
            ? (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            : (b3 << 24) | (b2 << 16) | (b1 << 8) | b0
    }

    private static func detectBOMlessUTF16Encoding(_ data: Data) -> String.Encoding? {
        guard data.count >= 4 else { return nil }
        let sampleLen = min(data.count, 4096) & ~1
        guard sampleLen >= 4 else { return nil }
        return data.withUnsafeBytes { raw -> String.Encoding? in
            guard let base = raw.baseAddress else { return nil }
            // Fast bail-out when there is no NUL byte in the header sample.
            guard memchr(base, 0, sampleLen) != nil else { return nil }
            let bytes = raw.bindMemory(to: UInt8.self)
            var evenNul = 0, oddNul = 0
            var leAscii = 0, beAscii = 0
            let pairs = sampleLen / 2
            for i in 0..<pairs {
                let b0 = bytes[i * 2]
                let b1 = bytes[i * 2 + 1]
                if b0 == 0 && b1 == 0 { return nil }
                if b0 == 0 {
                    evenNul += 1
                    if isTextASCII(b1) { beAscii += 1 }
                }
                if b1 == 0 {
                    oddNul += 1
                    if isTextASCII(b0) { leAscii += 1 }
                }
            }
            if oddNul >= 2 && evenNul == 0 && leAscii == oddNul && leAscii * 5 >= pairs {
                return .utf16LittleEndian
            }
            if evenNul >= 2 && oddNul == 0 && beAscii == evenNul && beAscii * 5 >= pairs {
                return .utf16BigEndian
            }
            return nil
        }
    }

    private static func isTextASCII(_ byte: UInt8) -> Bool {
        (byte >= 0x20 && byte <= 0x7E) || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
    }

    private static func isBinaryScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        if v == 0 || v == 0x7F { return true }
        if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0C && v != 0x0D { return true }
        return false
    }

    private struct ByteScan {
        var hasBinaryControlByte = false
        var firstHighOffset: Int? = nil
        var sawHighByte = false
        var sawNonFFHighByte = false
        var validUTF8MultibyteCount = 0
        var validUTF8MultibyteBytes = 0
        var invalidNonASCIIBytes = 0
        var trailingIncompleteUTF8Bytes = 0
        var onlyFFHighBytes: Bool { sawHighByte && !sawNonFFHighByte }
    }

    private static func scanBytes(_ data: Data) -> ByteScan {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var result = ByteScan()
            var i = 0
            let count = bytes.count
            while i < count {
                let b = bytes[i]
                if b < 0x80 {
                    if b == 0x00 || b == 0x7F || (b < 0x20 && b != 0x09 && b != 0x0A && b != 0x0C && b != 0x0D) {
                        result.hasBinaryControlByte = true
                        return result
                    }
                    i += 1
                    continue
                }
                if result.firstHighOffset == nil { result.firstHighOffset = i }
                result.sawHighByte = true
                if b != 0xFF { result.sawNonFFHighByte = true }

                // Check UTF-8 multibyte sequence validity starting at i.
                if b >= 0xC2 && b <= 0xDF {
                    if i + 1 < count {
                        let b1 = bytes[i + 1]
                        if b1 >= 0x80 && b1 <= 0xBF {
                            result.sawNonFFHighByte = true
                            result.validUTF8MultibyteCount += 1
                            result.validUTF8MultibyteBytes += 2
                            i += 2
                            continue
                        }
                    } else {
                        result.trailingIncompleteUTF8Bytes = 1
                        result.invalidNonASCIIBytes += 1
                        break
                    }
                } else if b >= 0xE0 && b <= 0xEF {
                    if i + 2 < count {
                        let b1 = bytes[i + 1], b2 = bytes[i + 2]
                        let validSecond = (b == 0xE0 ? (0xA0...0xBF).contains(b1)
                                           : b == 0xED ? (0x80...0x9F).contains(b1)
                                           : (0x80...0xBF).contains(b1))
                        if validSecond && (0x80...0xBF).contains(b2) {
                            result.sawNonFFHighByte = true
                            result.validUTF8MultibyteCount += 1
                            result.validUTF8MultibyteBytes += 3
                            i += 3
                            continue
                        }
                    } else {
                        let rem = count - i
                        if rem == 1 || (bytes[i + 1] >= 0x80 && bytes[i + 1] <= 0xBF) {
                            result.trailingIncompleteUTF8Bytes = rem
                        }
                        result.invalidNonASCIIBytes += rem
                        break
                    }
                } else if b >= 0xF0 && b <= 0xF4 {
                    if i + 3 < count {
                        let b1 = bytes[i + 1], b2 = bytes[i + 2], b3 = bytes[i + 3]
                        let validSecond = (b == 0xF0 ? (0x90...0xBF).contains(b1)
                                           : b == 0xF4 ? (0x80...0x8F).contains(b1)
                                           : (0x80...0xBF).contains(b1))
                        if validSecond && (0x80...0xBF).contains(b2) && (0x80...0xBF).contains(b3) {
                            result.sawNonFFHighByte = true
                            result.validUTF8MultibyteCount += 1
                            result.validUTF8MultibyteBytes += 4
                            i += 4
                            continue
                        }
                    } else {
                        let rem = count - i
                        var allCont = true
                        for k in 1..<rem where !(0x80...0xBF).contains(bytes[i + k]) { allCont = false; break }
                        if allCont { result.trailingIncompleteUTF8Bytes = rem }
                        result.invalidNonASCIIBytes += rem
                        break
                    }
                }

                result.invalidNonASCIIBytes += 1
                i += 1
            }
            return result
        }
    }

    private static func isLikelyCorruptedUTF8(_ scan: ByteScan, truncated: Bool) -> Bool {
        if scan.validUTF8MultibyteCount > 0 && scan.validUTF8MultibyteBytes >= scan.invalidNonASCIIBytes {
            return true
        }
        if !truncated && scan.trailingIncompleteUTF8Bytes > 0 && scan.invalidNonASCIIBytes == scan.trailingIncompleteUTF8Bytes {
            return true
        }
        return false
    }

    private static func looksLikeCyrillicText(_ text: String) -> Bool {
        var maxRun = 0
        var currentRun = 0
        var cyrillicCount = 0
        var nonASCIILetterCount = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0400...0x04FF).contains(v) {
                cyrillicCount += 1
                nonASCIILetterCount += 1
                currentRun += 1
                if currentRun > maxRun { maxRun = currentRun }
            } else {
                currentRun = 0
                if v >= 0x80 && CharacterSet.letters.contains(scalar) {
                    nonASCIILetterCount += 1
                }
            }
        }
        return maxRun >= 3 && cyrillicCount >= 3 && cyrillicCount * 2 >= max(1, nonASCIILetterCount)
    }

    private static func detectionSample(from data: Data, firstHighOffset: Int?, truncated: Bool) -> Data {
        let maxSample = 64 * 1024
        guard data.count > maxSample else {
            return trimSampleTail(data, truncated: truncated)
        }
        let highIndex = firstHighOffset.map { data.startIndex + $0 } ?? data.startIndex
        var start = data.startIndex
        if highIndex > data.startIndex {
            let lookback = min(256, highIndex - data.startIndex)
            let searchStart = highIndex - lookback
            if let nl = data[searchStart..<highIndex].lastIndex(of: 0x0A) {
                start = nl + 1
            } else {
                start = highIndex
            }
        }
        let end = min(data.endIndex, start + maxSample)
        let slice = Data(data[start..<end])
        return trimSampleTail(slice, truncated: truncated || end < data.endIndex)
    }

    private static func trimSampleTail(_ slice: Data, truncated: Bool) -> Data {
        guard truncated, slice.count > 16 else { return slice }
        if let firstHigh = slice.firstIndex(where: { $0 >= 0x80 }),
           let nl = slice.lastIndex(of: 0x0A),
           nl > firstHigh {
            return Data(slice[slice.startIndex...nl])
        }
        var trimmed = slice
        var dropped = 0
        while dropped < 3, let last = trimmed.last, last >= 0x80 {
            trimmed = trimmed.dropLast(1)
            dropped += 1
        }
        return trimmed
    }

    private static func decodeStrict(_ data: Data, encoding: String.Encoding, truncated: Bool) -> String? {
        if let text = String(data: data, encoding: encoding) { return text }
        guard truncated else { return nil }
        for removed in 1...min(3, data.count) {
            if let text = String(data: data.dropLast(removed), encoding: encoding) {
                return text
            }
        }
        return nil
    }

    /// Decodes UTF-8, leaving out only an incomplete final character. A valid
    /// character has at most four bytes; malformed bytes are never concealed.
    fileprivate static func completeUTF8Prefix(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        for removed in 1...min(3, data.count) {
            let prefix = data.dropLast(removed)
            let tail = Array(data.suffix(removed))
            let lead = tail.first ?? 0
            let expected = lead >= 0xC2 && lead <= 0xDF ? 2 : lead >= 0xE0 && lead <= 0xEF ? 3 : lead >= 0xF0 && lead <= 0xF4 ? 4 : 0
            if expected > removed && tail.dropFirst().allSatisfy({ $0 >= 0x80 && $0 <= 0xBF }),
               let text = String(data: prefix, encoding: .utf8) {
                return text
            }
        }
        return nil
    }
}

/// Read at most maxBytes + 1, so a changed file cannot bypass a prior stat limit.
enum BoundedFileReader {
    static let documentLimit = 32 * 1024 * 1024
    static func read(_ url: URL, maxBytes: Int) throws -> Data {
        var metadataURL = url
        metadataURL.removeAllCachedResourceValues()
        let values = try metadataURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        guard (values.fileSize ?? 0) <= maxBytes else {
            throw CocoaError(.fileReadTooLarge)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else { throw CocoaError(.fileReadTooLarge) }
        return data
    }
}

/// Quick Look Markdown read limits. TSV keeps its own bounded preview and the
/// app keeps `BoundedFileReader.documentLimit`.
enum MarkdownPreviewPolicy {
    static let previewLimit = 2 * 1024 * 1024
    static func readLimit(for url: URL) -> Int {
        url.pathExtension.lowercased() == "tsv" ? PreviewFileReader.previewLimit : previewLimit
    }

}

/// Localization keys for the incomplete-preview notice and the tail-window status line.
enum PreviewLimitNotice {
    /// The status line under the incomplete-preview panel, and its Follow counterpart.
    static let headStatus = "Showing the first %1$@ of %2$@; the rest is not shown. Click Follow Changes to see the end."
    static let limitedHeadStatus = "Showing the first %1$@ of %2$@."
    static let tailStatus = "Showing the last %1$@ of %2$@."
}

/// Chooses where a window that must start at or after `cut` begins: a line outside a
/// top-level fence that follows a blank line; otherwise the first line outside a fence
/// after the cut; otherwise the first line after the cut.
struct WindowStartFinder {
    let cut: UInt64
    let size: UInt64
    private(set) var safe: (byte: UInt64, line: Int)?
    private(set) var outsideFence: (byte: UInt64, line: Int)?
    private(set) var afterCut: (byte: UInt64, line: Int)?
    private(set) var linesBeforeCut = 0

    var start: (byte: UInt64, line: Int)? { safe ?? outsideFence ?? afterCut }

    /// Use as `MarkdownLineScanner.feed`'s callback; returns true once a safe line is found.
    mutating func lineEnded(next: UInt64, wasBlank: Bool, lines: Int, inFence: Bool) -> Bool {
        if next <= cut { linesBeforeCut = lines }
        guard next >= cut, next < size else { return false }
        if afterCut == nil { afterCut = (next, lines) }
        guard !inFence else { return false }
        if outsideFence == nil { outsideFence = (next, lines) }
        if wasBlank { safe = (next, lines); return true }
        return false
    }
}

/// Counts lines and tracks top-level fenced code blocks in bytes fed in chunks.
/// Fences inside list items or block quotes are not recognised.
struct MarkdownLineScanner {
    private(set) var offset: UInt64 = 0
    private(set) var line = 0
    private(set) var inFence = false
    private var fenceByte: UInt8 = 0
    private var fenceLength = 0
    // Current line: 0 leading spaces, 1 in a ` or ~ run, 2 after the run, 3 no fence marker.
    private var phase: UInt8 = 0
    private var leading = 0
    private var markerByte: UInt8 = 0
    private var run = 0
    private var trailing = false
    private var blank = true

    /// Feeds bytes. After each newline, `lineEnded` receives the next line's start,
    /// whether the ended line was blank, the lines completed and whether a fence is
    /// open after it; returning true stops the scan.
    mutating func feed(_ bytes: UnsafeRawBufferPointer, lineEnded: (_ next: UInt64, _ wasBlank: Bool, _ lines: Int, _ inFence: Bool) -> Bool) -> Bool {
        feedWithSnapshot(bytes) { state, wasBlank in
            lineEnded(state.offset, wasBlank, state.line, state.inFence)
        }
    }

    mutating func feedWithSnapshot(_ bytes: UnsafeRawBufferPointer, lineEnded: (_ state: MarkdownLineScanner, _ wasBlank: Bool) -> Bool) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        let start = offset
        var index = 0
        while index < bytes.count {
            // Once a line is known not to matter, jump to its end.
            if !blank && (phase == 3 || (phase == 2 && trailing)) {
                guard let newline = memchr(base + index, 0x0A, bytes.count - index) else { break }
                index = base.distance(to: UnsafeRawPointer(newline))
            }
            let byte = bytes[index]
            index += 1
            if byte == 0x0A {
                if run >= 3 {
                    if !inFence { inFence = true; fenceByte = markerByte; fenceLength = run }
                    else if markerByte == fenceByte && run >= fenceLength && !trailing { inFence = false }
                }
                let wasBlank = blank
                line += 1
                phase = 0; leading = 0; markerByte = 0; run = 0; trailing = false; blank = true
                offset = start + UInt64(index)
                let snapshot = self
                if lineEnded(snapshot, wasBlank) { return true }
                continue
            }
            let space = byte == 0x20 || byte == 0x09 || byte == 0x0D
            if !space { blank = false }
            switch phase {
            case 0:
                if byte == 0x20 && leading < 3 { leading += 1 }
                else if byte == 0x60 || byte == 0x7E { phase = 1; markerByte = byte; run = 1 }
                else { phase = 3 }
            case 1:
                if byte == markerByte { run += 1 } else { phase = 2; if !space { trailing = true } }
            case 2:
                if !space { trailing = true }
            default:
                break
            }
        }
        offset = start + UInt64(bytes.count)
        return false
    }
}

/// Identity and timestamps used to skip reading unchanged preview files.
struct PreviewFileRevision: Equatable {
    fileprivate let device: dev_t
    fileprivate let inode: ino_t
    let size: UInt64
    private let modified: timespec
    private let changed: timespec

    func hasSameIdentity(as other: PreviewFileRevision) -> Bool {
        device == other.device && inode == other.inode
    }

    fileprivate init(_ status: stat) throws {
        guard status.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnsupportedScheme) }
        device = status.st_dev
        inode = status.st_ino
        size = UInt64(status.st_size)
        modified = status.st_mtimespec
        changed = status.st_ctimespec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size &&
            lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec &&
            lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}

enum PreviewFileReader {
    /// Captures scanner state at a line boundary <= cut so append-only Follow polls
    /// scan only newly appended bytes instead of rescanning from byte 0.
    struct TailScanCheckpoint {
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        let scanner: MarkdownLineScanner
        let lastLineWasBlank: Bool
        let headSample: Data
        let boundarySample: Data
    }

    struct Snapshot {
        let content: String
        let isTruncated: Bool
        let revision: PreviewFileRevision
        var size: UInt64 { revision.size }
        /// For a tail window: where it starts in the file, and how many lines precede it.
        var startByte: UInt64 = 0
        var startLine = 0
        var tailCheckpoint: TailScanCheckpoint? = nil
        /// Diagnostic metric: bytes scanned while locating the tail window start.
        var bytesScanned: UInt64 = 0
    }
    static let previewLimit = 500 * 1024

    static func wrapMermaidIfNeeded(_ content: String, for url: URL) -> String {
        url.pathExtension.lowercased() == "mmd" ? "```mermaid\n\(content)\n```" : content
    }

    static func revision(at url: URL) throws -> PreviewFileRevision {
        var status = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return stat(path, &status)
        }
        guard result == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return try PreviewFileRevision(status)
    }

    private static func revision(of file: FileHandle) throws -> PreviewFileRevision {
        var status = stat()
        guard fstat(file.fileDescriptor, &status) == 0 else { throw CocoaError(.fileReadUnknown) }
        return try PreviewFileRevision(status)
    }

    static func read(_ url: URL, limit: Int = previewLimit) throws -> Snapshot {
        _ = try revision(at: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let revision = try revision(of: file)
        let data = try file.read(upToCount: limit + 1) ?? Data()
        let preview = try decode(data, limit: limit)
        let content = wrapMermaidIfNeeded(preview.content, for: url)
        return Snapshot(content: content, isTruncated: preview.isTruncated, revision: revision)
    }

    private static func readSample(_ file: FileHandle, at offset: UInt64, length: Int) -> Data {
        guard length > 0 else { return Data() }
        do {
            try file.seek(toOffset: offset)
            return try file.read(upToCount: length) ?? Data()
        } catch {
            return Data()
        }
    }

    /// Reads the end of a file, at most `window` bytes, starting at a line that is
    /// outside a top-level fenced code block and follows a blank line. Without such
    /// a line it starts at the first line outside a fence after the cut, then at the
    /// first line after the cut, then at the first character boundary after it.
    /// When `previous` carries a valid checkpoint for the same growing file, resumes
    /// from the checkpoint in O(delta) instead of rescanning from byte 0.
    static func readTail(_ url: URL, window: Int, previous: Snapshot? = nil) throws -> Snapshot {
        _ = try revision(at: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let revision = try revision(of: file)
        let size = revision.size
        let cut = size > UInt64(window) ? size - UInt64(window) : 0
        var headerSample = Data()
        if cut > 0 {
            headerSample = readSample(file, at: 0, length: Int(min(4096, size)))
            if let fixedUTF = DocumentTextDecoder.detectFixedWidthUTF(headerSample) {
                return try readFixedWidthUTFTail(file: file, url: url, revision: revision, cut: cut, info: fixedUTF)
            }
            try file.seek(toOffset: 0)
        }
        var finder = WindowStartFinder(cut: cut, size: size)
        var scanner = MarkdownLineScanner()
        var scanned: UInt64 = 0
        var bytesReadForScan: UInt64 = 0
        var lastBeforeCutScanner = scanner
        var lastBeforeCutWasBlank = false

        // Validate incremental checkpoint: same device/inode, non-shrinking, checkpoint <= cut,
        // non-empty samples, and unchanged head + boundary samples (catches in-place head rewrites).
        if cut > 0, let cp = previous?.tailCheckpoint,
           cp.device == revision.device, cp.inode == revision.inode,
           let prevSize = previous?.revision.size, size >= prevSize,
           cp.scanner.offset > 0, cp.scanner.offset <= cut,
           !cp.headSample.isEmpty, !cp.boundarySample.isEmpty {
            let headCheck = readSample(file, at: 0, length: cp.headSample.count)
            let boundaryOffset = cp.scanner.offset >= UInt64(cp.boundarySample.count)
                ? cp.scanner.offset - UInt64(cp.boundarySample.count) : 0
            let boundaryCheck = readSample(file, at: boundaryOffset, length: cp.boundarySample.count)
            if headCheck == cp.headSample && boundaryCheck == cp.boundarySample {
                scanner = cp.scanner
                lastBeforeCutScanner = cp.scanner
                lastBeforeCutWasBlank = cp.lastLineWasBlank
                scanned = cp.scanner.offset
                finder = WindowStartFinder(cut: cut, size: size)
                _ = finder.lineEnded(next: cp.scanner.offset, wasBlank: cp.lastLineWasBlank, lines: cp.scanner.line, inFence: cp.scanner.inFence)
                try file.seek(toOffset: scanned)
            } else {
                try file.seek(toOffset: 0)
            }
        }

        while cut > 0, finder.safe == nil, scanned < size {
            // Drain each chunk at once; otherwise a 1 GiB scan holds every chunk until the read returns.
            let more = try autoreleasepool { () throws -> Bool in
                guard let chunk = try file.read(upToCount: Int(min(4 * 1024 * 1024, size - scanned))), !chunk.isEmpty else { return false }
                scanned += UInt64(chunk.count)
                bytesReadForScan += UInt64(chunk.count)
                _ = chunk.withUnsafeBytes { bytes in
                    scanner.feedWithSnapshot(bytes) { state, wasBlank in
                        if state.offset <= cut {
                            // Capture exact scanner state at the latest line end <= cut.
                            lastBeforeCutScanner = state
                            lastBeforeCutWasBlank = wasBlank
                        }
                        return finder.lineEnded(next: state.offset, wasBlank: wasBlank, lines: state.line, inFence: state.inFence)
                    }
                }
                return true
            }
            if !more { break }
        }
        var chosen: (byte: UInt64, line: Int) = cut == 0 ? (0, 0) : finder.start ?? (cut, -1)
        if chosen.line < 0 {
            // One line spans the cut: begin at the next UTF-8 character boundary.
            try file.seek(toOffset: cut)
            let probe = try file.read(upToCount: 4) ?? Data()
            let skip = probe.prefix { $0 >= 0x80 && $0 <= 0xBF }.count
            chosen = (cut + UInt64(skip), finder.linesBeforeCut)
        }
        if chosen.byte > 0 && chosen.byte < 3 && headerSample.starts(with: [0xEF, 0xBB, 0xBF]) {
            chosen.byte = 3
        }
        var checkpoint: TailScanCheckpoint? = nil
        if cut > 0 && lastBeforeCutScanner.offset > 0 {
            let headSample = readSample(file, at: 0, length: Int(min(64, size)))
            let boundaryLen = Int(min(64, lastBeforeCutScanner.offset))
            let boundarySample = readSample(file, at: lastBeforeCutScanner.offset - UInt64(boundaryLen), length: boundaryLen)
            if !headSample.isEmpty && !boundarySample.isEmpty {
                checkpoint = TailScanCheckpoint(
                    device: revision.device,
                    inode: revision.inode,
                    scanner: lastBeforeCutScanner,
                    lastLineWasBlank: lastBeforeCutWasBlank,
                    headSample: headSample,
                    boundarySample: boundarySample
                )
            }
        }
        try file.seek(toOffset: chosen.byte)
        let data = try file.read(upToCount: Int(size - chosen.byte)) ?? Data()
        let decoded = try DocumentTextDecoder.decode(data, truncated: true).text
        return Snapshot(
            content: wrapMermaidIfNeeded(decoded, for: url),
            isTruncated: false,
            revision: revision,
            startByte: chosen.byte,
            startLine: chosen.line,
            tailCheckpoint: checkpoint,
            bytesScanned: bytesReadForScan
        )
    }

    private static func readFixedWidthUTFTail(
        file: FileHandle,
        url: URL,
        revision: PreviewFileRevision,
        cut: UInt64,
        info: DocumentTextDecoder.FixedWidthUTFInfo
    ) throws -> Snapshot {
        let size = revision.size
        let bom = UInt64(info.bomLength)
        let unit = UInt64(info.unitBytes)
        var startByte = max(bom, cut)
        let rem = (startByte - bom) % unit
        if rem != 0 {
            startByte += unit - rem
        }
        if startByte > size { startByte = size }
        try file.seek(toOffset: startByte)
        var rawTail = try file.read(upToCount: Int(size - startByte)) ?? Data()

        let bigEndian = info.encoding == .utf16BigEndian || info.encoding == .utf32BigEndian
        if info.unitBytes == 2 && rawTail.count >= 2 {
            let firstUnit = DocumentTextDecoder.utf16Unit(in: rawTail, at: rawTail.startIndex, bigEndian: bigEndian)
            if (0xDC00...0xDFFF).contains(firstUnit) {
                rawTail = rawTail.dropFirst(2)
                startByte += 2
            }
        }

        // Advance to the start of the first complete line inside the tail window when present.
        let step = info.unitBytes
        var offset = 0
        while offset + step <= rawTail.count {
            let scalar: UInt32 = step == 2
                ? UInt32(DocumentTextDecoder.utf16Unit(in: rawTail, at: rawTail.startIndex + offset, bigEndian: bigEndian))
                : DocumentTextDecoder.utf32Scalar(in: rawTail, at: rawTail.startIndex + offset, bigEndian: bigEndian)
            offset += step
            if scalar == 0x0A && offset < rawTail.count {
                rawTail = rawTail.dropFirst(offset)
                startByte += UInt64(offset)
                break
            }
        }

        let decoded = try DocumentTextDecoder.decodeFixedWidthUTF(rawTail, encoding: info.encoding, truncated: true)
        return Snapshot(
            content: wrapMermaidIfNeeded(decoded, for: url),
            isTruncated: false,
            revision: revision,
            startByte: startByte,
            startLine: 0,
            tailCheckpoint: nil,
            bytesScanned: 0
        )
    }

    static func decode(_ input: Data, limit: Int = previewLimit) throws -> (content: String, isTruncated: Bool) {
        let truncated = input.count > limit
        let data = Data(input.prefix(limit))
        let decoded = try DocumentTextDecoder.decode(data, truncated: truncated)
        return (decoded.text, truncated)
    }
}
