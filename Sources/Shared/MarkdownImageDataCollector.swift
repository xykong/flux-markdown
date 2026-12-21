import Darwin
import Foundation
import os.log

/// Why Quick Look could not show a local image, in priority order, with the notice's guidance.
enum UnreadableImageCause: CaseIterable, Sendable {
    case outsideReadableFolders, absolutePath, notFound

    var guidance: String {
        switch self {
        case .outsideReadableFolders:
            return "Quick Look can only read images inside your home folder. Open the document in FluxMarkdown to see them."
        case .absolutePath:
            return "Quick Look only shows images whose path is relative to the document. Open the document in FluxMarkdown to see the others."
        case .notFound:
            return "An image file was not found. Open the document in FluxMarkdown to see which one, then correct its path in your editor."
        }
    }
}

/// Pre-validated, descriptor-bound local image authorization record.
/// Captures the canonical URL, trusted root directory, relative path segments for
/// `openat(..., O_NOFOLLOW)` traversal, and kernel file identity (`st_dev`/`st_ino`)
/// so subsequent reads verify they open the exact authorized regular file.
struct AuthorizedLocalResource: Equatable, Hashable, Sendable {
    let canonicalURL: URL
    let trustedRootURL: URL
    let relativeComponents: [String]
    let identity: FileIdentity
    let rootIdentity: FileIdentity?
    let size: UInt64
    let mimeType: String
    let modifiedSec: Int
    let modifiedNsec: Int
    let changedSec: Int
    let changedNsec: Int

    init(
        canonicalURL: URL,
        trustedRootURL: URL,
        relativeComponents: [String],
        identity: FileIdentity,
        rootIdentity: FileIdentity? = nil,
        size: UInt64,
        mimeType: String,
        modifiedSec: Int,
        modifiedNsec: Int,
        changedSec: Int = 0,
        changedNsec: Int = 0
    ) {
        self.canonicalURL = canonicalURL
        self.trustedRootURL = trustedRootURL
        self.relativeComponents = relativeComponents
        self.identity = identity
        self.rootIdentity = rootIdentity
        self.size = size
        self.mimeType = mimeType
        self.modifiedSec = modifiedSec
        self.modifiedNsec = modifiedNsec
        self.changedSec = changedSec
        self.changedNsec = changedNsec
    }

    var canonicalPath: String { canonicalURL.path }

    func readBounded(
        maxBytes: Int,
        verifyRevision: Bool = false,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> Data {
        let result = try BoundedFileReader.readSecure(
            relativeTo: trustedRootURL,
            relativeComponents: relativeComponents,
            maxBytes: maxBytes,
            expectedIdentity: identity,
            expectedRootIdentity: rootIdentity,
            shouldCancel: shouldCancel
        )
        if verifyRevision {
            let preSize = result.stat.st_size >= 0 ? UInt64(result.stat.st_size) : UInt64.max
            let postSize = result.postStat.st_size >= 0 ? UInt64(result.postStat.st_size) : UInt64.max
            guard preSize == size,
                  postSize == size,
                  UInt64(result.data.count) == size,
                  FileIdentity(result.postStat) == identity,
                  result.stat.st_mtimespec.tv_sec == modifiedSec,
                  result.stat.st_mtimespec.tv_nsec == modifiedNsec,
                  result.postStat.st_mtimespec.tv_sec == modifiedSec,
                  result.postStat.st_mtimespec.tv_nsec == modifiedNsec,
                  result.postStat.st_ctimespec.tv_sec == result.stat.st_ctimespec.tv_sec,
                  result.postStat.st_ctimespec.tv_nsec == result.stat.st_ctimespec.tv_nsec,
                  (changedSec == 0 && changedNsec == 0) || (result.stat.st_ctimespec.tv_sec == changedSec && result.stat.st_ctimespec.tv_nsec == changedNsec) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return result.data
    }
}

/// Deduplicated inline image payload for Swift -> JS IPC: each canonical asset's data URL
/// is serialized once under a short asset ID, while path spellings map to that ID.
struct InlineImagePayload: Equatable, Sendable {
    let assets: [String: String]
    let aliases: [String: String]

    var isEmpty: Bool { assets.isEmpty }

    func resolvedDataURL(for key: String) -> String? {
        guard let id = aliases[key] else { return nil }
        return assets[id]
    }
}

enum MarkdownImageDataCollector {
    struct Limits: Equatable, Sendable {
        let maxImageCount: Int
        let maxImageBytes: UInt64
        let maxTotalBytes: UInt64
        let maxInlineTotalBytes: UInt64
        let maxSerializedIPCBytes: UInt64

        init(
            maxImageCount: Int,
            maxImageBytes: UInt64,
            maxTotalBytes: UInt64,
            maxInlineTotalBytes: UInt64? = nil,
            maxSerializedIPCBytes: UInt64? = nil
        ) {
            self.maxImageCount = maxImageCount
            self.maxImageBytes = maxImageBytes
            self.maxTotalBytes = maxTotalBytes
            let resolvedInline = maxInlineTotalBytes ?? min(maxTotalBytes, 8 * 1024 * 1024)
            self.maxInlineTotalBytes = resolvedInline
            self.maxSerializedIPCBytes = maxSerializedIPCBytes ?? max(16 * 1024, min(resolvedInline * 2 + 4096, 16 * 1024 * 1024))
        }

        /// Conservative inline + streaming budget for sandboxed Quick Look and legacy defaults.
        static let `default` = Limits(
            maxImageCount: 32,
            maxImageBytes: 8 * 1024 * 1024,
            maxTotalBytes: 8 * 1024 * 1024,
            maxInlineTotalBytes: 8 * 1024 * 1024,
            maxSerializedIPCBytes: 16 * 1024 * 1024
        )

        /// Streaming budget for the Host App and CLI, where raster images load on demand
        /// through `LocalSchemeHandler`. Inline SVG data URLs stay capped at 8 MiB raw / 16 MiB IPC.
        static let hostApp = Limits(
            maxImageCount: 256,
            maxImageBytes: 32 * 1024 * 1024,
            maxTotalBytes: 256 * 1024 * 1024,
            maxInlineTotalBytes: 8 * 1024 * 1024,
            maxSerializedIPCBytes: 16 * 1024 * 1024
        )
    }

    struct AnalysisResult {
        let authorizedResources: [AuthorizedLocalResource]
        let inlinePayload: InlineImagePayload
        let unreadableImageCause: UnreadableImageCause?
        let canonicalBaseDirectory: URL
        let prefixAliases: [(rawPrefix: String, canonicalPrefix: String)]

        var allowedFileURLs: Set<URL> {
            Set(authorizedResources.map(\.canonicalURL))
        }
    }

    /// Maximum UTF-16 length of a single image destination or reference label candidate.
    private static let maxCandidateUnits = 8192
    private static let maxReferenceLabelUnits = 1024

    /// Single-pass unified analysis: parses Markdown once to produce descriptor-bound
    /// authorized resources, deduplicated inline payload, and Quick Look unreadable-image cause.
    static func analyze(
        from markdownURL: URL,
        content: String,
        limits: Limits = .default,
        inlineFileExtensions: Set<String>? = nil,
        includeInlinePayload: Bool = true,
        absoluteImageFolders: [URL] = [],
        readableRoots: [URL]? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) -> AnalysisResult {
        let rawBaseDir = markdownURL.deletingLastPathComponent().standardizedFileURL
        let canonicalBaseDir = rawBaseDir.resolvingSymlinksInPath().standardizedFileURL
        var prefixAliases: [(rawPrefix: String, canonicalPrefix: String)] = []
        if rawBaseDir.path != canonicalBaseDir.path {
            prefixAliases.append((rawBaseDir.path, canonicalBaseDir.path))
        }
        var folderPairs: [(rawComponents: [String], canonicalRoot: URL, canonicalComponents: [String])] = []
        for folder in absoluteImageFolders {
            let rawFolder = folder.standardizedFileURL
            let canonicalFolder = rawFolder.resolvingSymlinksInPath().standardizedFileURL
            folderPairs.append((rawFolder.pathComponents, canonicalFolder, canonicalFolder.pathComponents))
            if rawFolder.path != canonicalFolder.path {
                prefixAliases.append((rawFolder.path, canonicalFolder.path))
            }
        }

        let scan = scanImagePathMatches(in: content, shouldCancel: shouldCancel)
        let matches = scan.matches

        let budgeted = resolveAndBudget(
            matches: matches,
            canonicalBaseDirectory: canonicalBaseDir,
            folderPairs: folderPairs,
            limits: limits,
            shouldCancel: shouldCancel
        )

        let payload: InlineImagePayload
        if includeInlinePayload {
            payload = buildInlinePayload(
                from: budgeted,
                limits: limits,
                fileExtensions: inlineFileExtensions,
                shouldCancel: shouldCancel
            )
        } else {
            payload = InlineImagePayload(assets: [:], aliases: [:])
        }

        let cause: UnreadableImageCause?
        if let readableRoots {
            cause = computeUnreadableImageCause(
                matches: matches,
                canonicalBaseDirectory: canonicalBaseDir,
                readableRoots: readableRoots,
                shouldCancel: shouldCancel
            )
        } else {
            cause = nil
        }

        var uniqueResources: [AuthorizedLocalResource] = []
        var seenCanonical = Set<URL>()
        for ref in budgeted where seenCanonical.insert(ref.resource.canonicalURL).inserted {
            uniqueResources.append(ref.resource)
        }

        return AnalysisResult(
            authorizedResources: uniqueResources,
            inlinePayload: payload,
            unreadableImageCause: cause,
            canonicalBaseDirectory: canonicalBaseDir,
            prefixAliases: prefixAliases
        )
    }

    static func collectImageData(
        from markdownURL: URL,
        content: String,
        limits: Limits = .default,
        fileExtensions: Set<String>? = nil,
        absoluteImageFolders: [URL] = []
    ) -> [String: String] {
        let analysis = analyze(
            from: markdownURL,
            content: content,
            limits: limits,
            inlineFileExtensions: fileExtensions,
            includeInlinePayload: true,
            absoluteImageFolders: absoluteImageFolders,
            readableRoots: nil
        )
        // Expand into flat [alias: dataURL] while respecting maxSerializedIPCBytes.
        var flat: [String: String] = [:]
        var serializedBytes: UInt64 = 2 // "{}"
        for (alias, assetID) in analysis.inlinePayload.aliases.sorted(by: { $0.key < $1.key }) {
            guard let dataURL = analysis.inlinePayload.assets[assetID] else { continue }
            let entryCost = UInt64(alias.utf8.count + dataURL.utf8.count + 6)
            guard serializedBytes <= limits.maxSerializedIPCBytes,
                  entryCost <= limits.maxSerializedIPCBytes - serializedBytes else {
                LocalResourceDiagnostics.log(CocoaError(.fileReadTooLarge), operation: "inline-ipc-budget")
                continue
            }
            flat[alias] = dataURL
            serializedBytes += entryCost
        }
        return flat
    }

    static func referencedLocalImageURLs(
        from markdownURL: URL,
        content: String,
        limits: Limits = .default,
        absoluteImageFolders: [URL] = []
    ) -> Set<URL> {
        analyze(
            from: markdownURL,
            content: content,
            limits: limits,
            includeInlinePayload: false,
            absoluteImageFolders: absoluteImageFolders,
            readableRoots: nil
        ).allowedFileURLs
    }

    /// Single source of truth for WebKit-decodable local image extensions and MIME types.
    static func mimeType(for url: URL) -> String? {
        mimeType(forPathExtension: url.pathExtension)
    }

    static func mimeType(forPathExtension ext: String) -> String? {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "apng": return "image/apng"
        case "jpg", "jpeg", "jfif": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "bmp": return "image/bmp"
        case "ico": return "image/x-icon"
        case "tif", "tiff": return "image/tiff"
        default: return nil
        }
    }

    /// Distinguishes trailing URL query/fragment suffixes (`plain.png?raw=true`,
    /// `icon.svg#gh-dark-mode-only`) from literal `#`/`?` characters inside filenames
    /// (`screenshot #1.png`, `C# notes/icon.svg#gh-dark-mode-only`).
    /// Runs in O(N) with zero URL allocations or repeated prefix copies.
    static func stripLocalImageSuffix(_ raw: String) -> String {
        let bytes = Array(raw.utf8)
        let len = bytes.count
        var i = 0
        while i < len {
            let b = bytes[i]
            if b == 0x3F || b == 0x23 { // '?' or '#'
                if hasSupportedImageExtension(in: bytes, endingAt: i) {
                    return String(decoding: bytes[0..<i], as: UTF8.self)
                }
            }
            i += 1
        }
        return raw
    }

    private static func hasSupportedImageExtension(in bytes: [UInt8], endingAt end: Int) -> Bool {
        // Max supported extension length is 4 ("jpeg", "jfif", "webp", "avif", "heic", "heif", "tiff", "apng").
        let searchStart = max(0, end - 5)
        var dotIndex: Int? = nil
        var j = end - 1
        while j >= searchStart {
            if bytes[j] == 0x2E { // '.'
                dotIndex = j
                break
            }
            if bytes[j] == 0x2F { // '/'
                return false
            }
            j -= 1
        }
        guard let dot = dotIndex, dot > 0, dot + 1 < end else { return false }
        let ext = String(decoding: bytes[(dot + 1)..<end], as: UTF8.self)
        return mimeType(forPathExtension: ext) != nil
    }

    /// Escapes stray `%` characters (not followed by two hex digits) before performing
    /// exactly one percent-decode so mixed paths like `a%20b%.png` decode to `a b%.png`,
    /// matching markdown-it and `LocalSchemeHandler`.
    static func decodePercentEscapesLenient(_ value: String) -> String {
        guard value.contains("%") else { return value }
        let bytes = Array(value.utf8)
        let len = bytes.count
        var normalized = [UInt8]()
        normalized.reserveCapacity(len + 8)
        func isHex(_ b: UInt8) -> Bool {
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
        }
        var i = 0
        while i < len {
            if bytes[i] == 0x25 { // '%'
                if i + 2 < len && isHex(bytes[i + 1]) && isHex(bytes[i + 2]) {
                    normalized.append(bytes[i])
                    normalized.append(bytes[i + 1])
                    normalized.append(bytes[i + 2])
                    i += 3
                    continue
                } else {
                    normalized.append(0x25) // %
                    normalized.append(0x32) // 2
                    normalized.append(0x35) // 5
                    i += 1
                    continue
                }
            }
            normalized.append(bytes[i])
            i += 1
        }
        let escaped = String(decoding: normalized, as: UTF8.self)
        return escaped.removingPercentEncoding ?? value
    }

    private struct LocalImageReference {
        let location: Int
        let path: String
        let resource: AuthorizedLocalResource
    }

    private static func buildInlinePayload(
        from references: [LocalImageReference],
        limits: Limits,
        fileExtensions: Set<String>?,
        shouldCancel: (() -> Bool)?
    ) -> InlineImagePayload {
        var assets: [String: String] = [:]
        var aliases: [String: String] = [:]
        var assetIDByCanonicalURL: [URL: String] = [:]
        var collectedImageCount = 0
        var collectedRawBytes: UInt64 = 0
        var serializedIPCBytes: UInt64 = 32 // {"assets":{},"aliases":{}}

        for reference in references {
            if shouldCancel?() == true { break }
            let resource = reference.resource
            if let fileExtensions, !fileExtensions.contains(resource.canonicalURL.pathExtension.lowercased()) {
                continue
            }

            let assetID: String
            if let existingID = assetIDByCanonicalURL[resource.canonicalURL] {
                // Canonical resource already inlined: reuse without double-charging image count or raw bytes.
                assetID = existingID
            } else {
                guard collectedImageCount < limits.maxImageCount else { break }
                guard collectedRawBytes < limits.maxInlineTotalBytes else { continue }
                let remainingRaw = limits.maxInlineTotalBytes - collectedRawBytes
                let readCap = min(limits.maxImageBytes, remainingRaw)
                guard resource.size <= readCap, readCap <= UInt64(Int.max) else { continue }

                let data: Data
                do {
                    data = try resource.readBounded(maxBytes: Int(readCap), shouldCancel: shouldCancel)
                } catch {
                    LocalResourceDiagnostics.log(error, operation: "inline-read")
                    continue
                }
                let actualBytes = UInt64(data.count)
                guard actualBytes <= readCap, actualBytes <= remainingRaw else { continue }

                let dataURL = "data:\(resource.mimeType);base64,\(data.base64EncodedString())"
                let candidateID = "a\(collectedImageCount)"
                // Exact JSON-escaped UTF-8 byte cost including quotes, escaped slashes/quotes/controls, colon, comma.
                let assetSerializedCost = Self.jsonEscapedUTF8ByteCount(candidateID) + Self.jsonEscapedUTF8ByteCount(dataURL) + 2
                guard serializedIPCBytes <= limits.maxSerializedIPCBytes,
                      assetSerializedCost <= limits.maxSerializedIPCBytes - serializedIPCBytes else {
                    LocalResourceDiagnostics.log(CocoaError(.fileReadTooLarge), operation: "inline-ipc-budget")
                    continue
                }

                assets[candidateID] = dataURL
                assetIDByCanonicalURL[resource.canonicalURL] = candidateID
                assetID = candidateID
                collectedImageCount += 1
                collectedRawBytes += actualBytes
                serializedIPCBytes += assetSerializedCost
            }

            let imagePath = reference.path
            let strippedPath = stripLocalImageSuffix(imagePath)
            var keys = [imagePath]
            if strippedPath != imagePath { keys.append(strippedPath) }

            for key in keys {
                var variants = [key]
                if key.hasPrefix("./") {
                    variants.append(String(key.dropFirst(2)))
                } else if !key.hasPrefix("/"), !key.lowercased().hasPrefix("file://") {
                    variants.append("./\(key)")
                }
                for variant in variants where aliases[variant] == nil {
                    let aliasCost = Self.jsonEscapedUTF8ByteCount(variant) + Self.jsonEscapedUTF8ByteCount(assetID) + 2
                    if serializedIPCBytes <= limits.maxSerializedIPCBytes,
                       aliasCost <= limits.maxSerializedIPCBytes - serializedIPCBytes {
                        aliases[variant] = assetID
                        serializedIPCBytes += aliasCost
                    }
                }
            }
        }

        // Verify actual serialized JSON size fits inside `limits.maxSerializedIPCBytes` (accounting for
        // outer wrapper keys and Foundation JSONSerialization escaping), trimming trailing entries if ever over.
        let wrapperOverhead: UInt64 = 48
        if serializedIPCBytes + wrapperOverhead > limits.maxSerializedIPCBytes || !assets.isEmpty {
            let probe: [String: Any] = ["imageAssets": assets, "imageAliases": aliases]
            if let encoded = try? JSONSerialization.data(withJSONObject: probe),
               UInt64(encoded.count) > limits.maxSerializedIPCBytes {
                // Trim aliases first (longest first) and then assets if needed so IPC strictly obeys budget.
                let sortedAliases = aliases.keys.sorted { $0.utf8.count > $1.utf8.count }
                for k in sortedAliases {
                    aliases.removeValue(forKey: k)
                    if let d = try? JSONSerialization.data(withJSONObject: ["imageAssets": assets, "imageAliases": aliases]),
                       UInt64(d.count) <= limits.maxSerializedIPCBytes {
                        break
                    }
                }
                if let d = try? JSONSerialization.data(withJSONObject: ["imageAssets": assets, "imageAliases": aliases]),
                   UInt64(d.count) > limits.maxSerializedIPCBytes {
                    let sortedAssets = assets.keys.sorted { (assets[$0]?.utf8.count ?? 0) > (assets[$1]?.utf8.count ?? 0) }
                    for assetKey in sortedAssets {
                        assets.removeValue(forKey: assetKey)
                        aliases = aliases.filter { $0.value != assetKey }
                        if let d2 = try? JSONSerialization.data(withJSONObject: ["imageAssets": assets, "imageAliases": aliases]),
                           UInt64(d2.count) <= limits.maxSerializedIPCBytes {
                            break
                        }
                    }
                }
            }
        }

        return InlineImagePayload(assets: assets, aliases: aliases)
    }

    /// Upper-bound exact UTF-8 byte count produced by Foundation's `JSONSerialization` for a JSON string literal.
    private static func jsonEscapedUTF8ByteCount(_ string: String) -> UInt64 {
        var bytes: UInt64 = 2 // enclosing quotes
        for b in string.utf8 {
            switch b {
            case 0x22, 0x5C, 0x2F, 0x08, 0x0C, 0x0A, 0x0D, 0x09:
                bytes += 2 // escaped as \" \\ \/ \b \f \n \r \t
            case 0x00..<0x20:
                bytes += 6 // escaped as \u00XX
            default:
                bytes += 1
            }
        }
        return bytes
    }

    /// Replaces fenced code blocks, indented code blocks, inline code spans, and HTML comments
    /// with ASCII spaces (preserving newlines and UTF-16 length) in guaranteed O(N) time so
    /// example syntax never steals image budget or triggers false unreadable-image warnings.
    static func maskCodeAndComments(_ content: String) -> String {
        maskCodeAndCommentsWithStats(content, shouldCancel: nil).masked
    }

    private struct MaskResult {
        let masked: String
        let operations: Int
    }

    private static func maskCodeAndCommentsWithStats(_ content: String, shouldCancel: (() -> Bool)?) -> MaskResult {
        var units = Array(content.utf16)
        let count = units.count
        var ops = 0
        let space: UInt16 = 0x20
        let tab: UInt16 = 0x09
        let lf: UInt16 = 0x0A
        let cr: UInt16 = 0x0D
        let backtick: UInt16 = 0x60
        let tilde: UInt16 = 0x7E
        let gt: UInt16 = 0x3E
        let lt: UInt16 = 0x3C
        let bang: UInt16 = 0x21
        let dash: UInt16 = 0x2D

        func maskRange(_ start: Int, _ end: Int) {
            var k = start
            while k < end {
                if units[k] != lf && units[k] != cr {
                    units[k] = space
                }
                k += 1
            }
            ops += max(0, end - start)
        }

        func isListMarker(at index: Int, lineEnd: Int) -> Bool {
            guard index < lineEnd else { return false }
            let u = units[index]
            // Unordered: -, *, + followed by space/tab or EOL
            if u == 0x2D || u == 0x2A || u == 0x2B {
                return index + 1 >= lineEnd || units[index + 1] == space || units[index + 1] == tab || units[index + 1] == cr
            }
            // Ordered: 1-9 digits followed by '.' or ')' + space/tab/EOL
            if u >= 0x30 && u <= 0x39 {
                var q = index
                var digits = 0
                while q < lineEnd && units[q] >= 0x30 && units[q] <= 0x39 && digits < 9 {
                    q += 1; digits += 1
                }
                if q < lineEnd && (units[q] == 0x2E || units[q] == 0x29) {
                    return q + 1 >= lineEnd || units[q + 1] == space || units[q + 1] == tab || units[q + 1] == cr
                }
            }
            return false
        }

        func findCommentClose(from start: Int, limit: Int) -> Int? {
            var j = start
            while j + 2 < limit {
                ops += 1
                if units[j] == dash && units[j + 1] == dash && units[j + 2] == gt {
                    return j + 3
                }
                j += 1
            }
            return nil
        }

        // Pass 1 (O(N)): Block-level masking in lexical order:
        // - Fenced code blocks (terminated when blockquote nesting shrinks!)
        // - Block HTML comments (`<!-- ... -->`) in lexical order so comments do not open fences
        // - Indented code blocks (4+ columns after blank line / start-of-doc, outside list continuations)
        var inFence = false
        var fenceChar: UInt16 = 0
        var fenceLen = 0
        var fenceBQDepth = 0
        var inBlockComment = false
        var blockCommentBQDepth = 0
        var canStartIndentedCode = true
        var inIndentedCode = false
        var inListItem = false
        var prevBQDepth = 0

        var lineStart = 0
        while lineStart < count {
            if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
            var lineEnd = lineStart
            while lineEnd < count && units[lineEnd] != lf { lineEnd += 1 }
            let nextLineStart = lineEnd < count ? lineEnd + 1 : count
            ops += (lineEnd - lineStart) + 1

            // Count blockquote nesting depth and measure post-blockquote indentation columns.
            var p = lineStart
            var bqDepth = 0
            while p < lineEnd {
                var probe = p
                var spaces = 0
                while probe < lineEnd && units[probe] == space && spaces < 3 {
                    probe += 1; spaces += 1
                }
                if probe < lineEnd && units[probe] == gt {
                    bqDepth += 1
                    p = probe + 1
                    if p < lineEnd && (units[p] == space || units[p] == tab) { p += 1 }
                } else {
                    break
                }
            }

            // Leaving a blockquote terminates any fence or HTML block comment opened inside it.
            if inFence && bqDepth < fenceBQDepth {
                inFence = false
                fenceChar = 0
                fenceLen = 0
                fenceBQDepth = 0
            }
            if inBlockComment && bqDepth < blockCommentBQDepth {
                inBlockComment = false
                blockCommentBQDepth = 0
            }
            if bqDepth != prevBQDepth {
                canStartIndentedCode = true
                inIndentedCode = false
                inListItem = false
                prevBQDepth = bqDepth
            }

            // Compute indentation columns after blockquote prefix.
            var indentCols = 0
            var contentStart = p
            while contentStart < lineEnd {
                let u = units[contentStart]
                if u == space {
                    indentCols += 1
                    contentStart += 1
                } else if u == tab {
                    indentCols += 4 - (indentCols % 4)
                    contentStart += 1
                } else {
                    break
                }
            }
            let isBlankLine = (contentStart == lineEnd) || (contentStart + 1 == lineEnd && units[contentStart] == cr)

            if inFence {
                var closes = false
                if indentCols <= 3 && contentStart < lineEnd && units[contentStart] == fenceChar {
                    var run = 0
                    while contentStart + run < lineEnd && units[contentStart + run] == fenceChar { run += 1 }
                    if run >= fenceLen {
                        var q = contentStart + run
                        var trailingOnlyWS = true
                        while q < lineEnd {
                            if units[q] != space && units[q] != tab && units[q] != cr {
                                trailingOnlyWS = false
                                break
                            }
                            q += 1
                        }
                        closes = trailingOnlyWS
                    }
                }
                maskRange(lineStart, lineEnd)
                if closes {
                    inFence = false
                    fenceChar = 0
                    fenceLen = 0
                    fenceBQDepth = 0
                    canStartIndentedCode = true
                }
                lineStart = nextLineStart
                continue
            }

            if inBlockComment {
                if let closeEnd = findCommentClose(from: lineStart, limit: lineEnd) {
                    maskRange(lineStart, closeEnd)
                    inBlockComment = false
                    blockCommentBQDepth = 0
                } else {
                    maskRange(lineStart, lineEnd)
                }
                lineStart = nextLineStart
                continue
            }

            if isBlankLine {
                canStartIndentedCode = true
                lineStart = nextLineStart
                continue
            }

            // Indented code block: >= 4 columns after start-of-doc, blank line, or previous indented code,
            // when not continuing a list item.
            if indentCols >= 4 && (inIndentedCode || (canStartIndentedCode && !inListItem)) {
                inIndentedCode = true
                canStartIndentedCode = true
                maskRange(lineStart, lineEnd)
                lineStart = nextLineStart
                continue
            }
            inIndentedCode = false

            // Check block-start HTML comment (`<!--` with <= 3 leading spaces) BEFORE fence opening.
            if indentCols <= 3 && contentStart + 3 < lineEnd
                && units[contentStart] == lt
                && units[contentStart + 1] == bang
                && units[contentStart + 2] == dash
                && units[contentStart + 3] == dash {
                if let closeEnd = findCommentClose(from: contentStart + 4, limit: lineEnd) {
                    maskRange(contentStart, closeEnd)
                } else {
                    maskRange(contentStart, lineEnd)
                    inBlockComment = true
                    blockCommentBQDepth = bqDepth
                }
                canStartIndentedCode = false
                inListItem = false
                lineStart = nextLineStart
                continue
            }

            // Check fenced code block opener (` ``` ` or `~~~`, <= 3 leading spaces).
            if indentCols <= 3 && contentStart < lineEnd && (units[contentStart] == backtick || units[contentStart] == tilde) {
                let ch = units[contentStart]
                var run = 0
                while contentStart + run < lineEnd && units[contentStart + run] == ch { run += 1 }
                if run >= 3 {
                    var validInfo = true
                    if ch == backtick {
                        var q = contentStart + run
                        while q < lineEnd {
                            if units[q] == backtick { validInfo = false; break }
                            q += 1
                        }
                    }
                    if validInfo {
                        inFence = true
                        fenceChar = ch
                        fenceLen = run
                        fenceBQDepth = bqDepth
                        canStartIndentedCode = false
                        inListItem = false
                        maskRange(lineStart, lineEnd)
                        lineStart = nextLineStart
                        continue
                    }
                }
            }

            if indentCols <= 3 && isListMarker(at: contentStart, lineEnd: lineEnd) {
                inListItem = true
            } else if indentCols == 0 {
                inListItem = false
            }
            canStartIndentedCode = false
            lineStart = nextLineStart
        }

        // Pass 2 (strictly O(N)): Mask inline code spans (`...`) within paragraph blocks
        // (never across blank lines!) and inline HTML comments (`<!-- ... -->`).
        // Pre-index backtick runs per paragraph so unmatched backticks never cause quadratic scans.
        var paraStart = 0
        var noMoreInlineCommentClose = false
        var lastKnownCommentClose = -1

        while paraStart < count {
            if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
            // Find end of current paragraph (a blank line or EOF).
            var paraEnd = paraStart
            var scanPos = paraStart
            while scanPos < count {
                var lineEnd = scanPos
                while lineEnd < count && units[lineEnd] != lf { lineEnd += 1 }
                var wsOnly = true
                var q = scanPos
                while q < lineEnd {
                    if units[q] != space && units[q] != tab && units[q] != cr {
                        wsOnly = false; break
                    }
                    q += 1
                }
                if wsOnly {
                    paraEnd = scanPos
                    scanPos = lineEnd < count ? lineEnd + 1 : count
                    break
                }
                paraEnd = lineEnd < count ? lineEnd + 1 : count
                scanPos = paraEnd
            }

            if paraEnd > paraStart {
                // Collect backtick runs inside [paraStart..<paraEnd] in one linear pass.
                var runsByLength: [Int: [Int]] = [:]
                var k = paraStart
                while k < paraEnd {
                    ops += 1
                    if units[k] == backtick {
                        var run = 0
                        while k + run < paraEnd && units[k + run] == backtick { run += 1 }
                        runsByLength[run, default: []].append(k)
                        k += run
                    } else {
                        k += 1
                    }
                }
                var cursorByLength: [Int: Int] = [:]

                var i = paraStart
                while i < paraEnd {
                    ops += 1
                    if units[i] == backtick {
                        var run = 0
                        while i + run < paraEnd && units[i + run] == backtick { run += 1 }
                        if let positions = runsByLength[run] {
                            var cursor = cursorByLength[run] ?? 0
                            while cursor < positions.count && positions[cursor] <= i {
                                cursor += 1
                            }
                            cursorByLength[run] = cursor
                            if cursor < positions.count {
                                let closeStart = positions[cursor]
                                let closeEnd = closeStart + run
                                maskRange(i, closeEnd)
                                cursorByLength[run] = cursor + 1
                                i = closeEnd
                                continue
                            }
                        }
                        i += run
                        continue
                    }

                    if !noMoreInlineCommentClose
                        && i + 3 < count
                        && units[i] == lt && units[i + 1] == bang && units[i + 2] == dash && units[i + 3] == dash {
                        let closeEnd: Int?
                        if lastKnownCommentClose > i + 3 {
                            closeEnd = lastKnownCommentClose
                        } else {
                            let found = findCommentClose(from: i + 4, limit: count)
                            if let found {
                                lastKnownCommentClose = found
                                closeEnd = found
                            } else {
                                noMoreInlineCommentClose = true
                                closeEnd = nil
                            }
                        }
                        if let end = closeEnd {
                            maskRange(i, end)
                            i = min(end, paraEnd)
                            if end > paraEnd {
                                // Comment spanned past paragraph boundary; advance outer paraStart too.
                                scanPos = max(scanPos, end)
                            }
                            continue
                        }
                    }

                    i += 1
                }
            }

            if scanPos <= paraStart {
                paraStart = paraStart + 1
            } else {
                paraStart = scanPos
            }
        }

        return MaskResult(masked: String(utf16CodeUnits: units, count: units.count), operations: ops)
    }

    struct ScanStats {
        let matches: [(location: Int, path: String)]
        let operations: Int
    }

    /// Exposed for linear-complexity regression tests.
    static func scanImagePathMatchesForTesting(in content: String) -> ScanStats {
        scanImagePathMatches(in: content, shouldCancel: nil)
    }

    /// Normalizes a CommonMark/markdown-it reference label by collapsing whitespace runs
    /// and applying Unicode full case folding (`lowercased().uppercased()`), matching `markdown-it`'s
    /// `normalizeReference` (`Straße` == `STRASSE`, `A\nB` == `A B`).
    static func normalizeReferenceLabel(_ value: String) -> String {
        value.split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
            .uppercased()
    }

    /// Parses a CommonMark link/image destination starting at `start` (up to `limit`):
    /// - Angle-bracket form `<...>` allowing spaces and backslash escapes (no raw `<`, `>`, or newline).
    /// - Bare form allowing balanced parentheses and backslash escapes (no ASCII control/whitespace).
    /// Returns `(destination, nextIndex)` where `nextIndex` points immediately after the destination.
    static func parseCommonMarkDestination(
        units: [UInt16],
        from start: Int,
        limit: Int,
        stopAtUnbalancedClosingParen: Bool,
        ops: inout Int
    ) -> (destination: String, nextIndex: Int)? {
        func isWS(_ u: UInt16) -> Bool { u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0D || u == 0x0C }
        guard start < limit else { return nil }
        var p = start
        if units[p] == 0x3C { // '<'
            p += 1
            let destStart = p
            let destLimit = min(limit, destStart + maxCandidateUnits)
            while p < destLimit && units[p] != 0x3E && units[p] != 0x3C && units[p] != 0x0A && units[p] != 0x0D {
                ops += 1
                if units[p] == 0x5C && p + 1 < destLimit { p += 2; continue }
                p += 1
            }
            guard p < destLimit && units[p] == 0x3E else { return nil }
            let raw = String(utf16CodeUnits: Array(units[destStart..<p]), count: p - destStart)
            return (unescapeMarkdownDestination(raw), p + 1)
        } else {
            let destStart = p
            let destLimit = min(limit, destStart + maxCandidateUnits)
            var parenDepth = 0
            while p < destLimit && !isWS(units[p]) && units[p] > 0x1F {
                ops += 1
                let u = units[p]
                if u == 0x5C && p + 1 < destLimit { p += 2; continue }
                if u == 0x28 {
                    parenDepth += 1
                } else if u == 0x29 {
                    if parenDepth == 0 {
                        if stopAtUnbalancedClosingParen { break }
                        return nil
                    }
                    parenDepth -= 1
                }
                p += 1
            }
            guard p > destStart && p <= destLimit && parenDepth == 0 else { return nil }
            let raw = String(utf16CodeUnits: Array(units[destStart..<p]), count: p - destStart)
            return (unescapeMarkdownDestination(raw), p)
        }
    }

    /// Strips CommonMark block container prefixes (nested blockquotes `>` and list markers `-`/`*`/`+`/`1.`/`1)`)
    /// from the beginning of a line slice `units[lineStart..<lineEnd]`.
    private static func stripContainerPrefixes(units: [UInt16], from start: Int, lineEnd: Int) -> Int {
        var p = start
        while p < lineEnd {
            var indent = 0
            var q = p
            while q < lineEnd && (units[q] == 0x20 || units[q] == 0x09) && indent < 4 {
                indent += (units[q] == 0x09) ? (4 - (indent % 4)) : 1
                q += 1
            }
            if indent > 3 || q >= lineEnd {
                return q
            }
            let ch = units[q]
            // Blockquote marker `>` with optional following space.
            if ch == 0x3E {
                q += 1
                if q < lineEnd && (units[q] == 0x20 || units[q] == 0x09) { q += 1 }
                p = q
                continue
            }
            // Unordered list marker `-`, `*`, `+` followed by space/tab.
            if (ch == 0x2D || ch == 0x2A || ch == 0x2B),
               q + 1 < lineEnd, (units[q + 1] == 0x20 || units[q + 1] == 0x09) {
                q += 1
                while q < lineEnd && (units[q] == 0x20 || units[q] == 0x09) { q += 1 }
                p = q
                continue
            }
            // Ordered list marker `1.` or `1)` (1-9 digits) followed by space/tab.
            if ch >= 0x30 && ch <= 0x39 {
                var d = q
                while d < lineEnd && d - q < 9 && units[d] >= 0x30 && units[d] <= 0x39 { d += 1 }
                if d < lineEnd && (units[d] == 0x2E || units[d] == 0x29),
                   d + 1 < lineEnd, (units[d + 1] == 0x20 || units[d + 1] == 0x09) {
                    q = d + 1
                    while q < lineEnd && (units[q] == 0x20 || units[q] == 0x09) { q += 1 }
                    p = q
                    continue
                }
            }
            return q
        }
        return p
    }

    /// Strips optional blockquote markers (`> `) from the start of a continuation line inside a multi-line label.
    private static func stripBlockquoteContinuationPrefix(units: [UInt16], from start: Int, lineEnd: Int) -> Int {
        var p = start
        while p < lineEnd {
            var q = p
            var spaces = 0
            while q < lineEnd && units[q] == 0x20 && spaces < 3 { spaces += 1; q += 1 }
            if q < lineEnd && units[q] == 0x3E {
                q += 1
                if q < lineEnd && (units[q] == 0x20 || units[q] == 0x09) { q += 1 }
                p = q
                continue
            }
            break
        }
        return p
    }

    /// Single-pass O(N) CommonMark reference definition collector supporting blockquotes, list items,
    /// multi-line labels, escaped brackets (`a\]b`), optional newline after `:`, angle-bracket destinations,
    /// balanced parentheses, and Unicode reference normalization.
    static func collectReferenceDefinitions(
        units: [UInt16],
        ops: inout Int,
        shouldCancel: (() -> Bool)?
    ) -> [String: String] {
        let len = units.count
        var definitions: [String: String] = [:]
        let lf: UInt16 = 0x0A
        let cr: UInt16 = 0x0D
        let space: UInt16 = 0x20
        let tab: UInt16 = 0x09
        let lBracket: UInt16 = 0x5B
        let rBracket: UInt16 = 0x5D
        let colon: UInt16 = 0x3A
        let backslash: UInt16 = 0x5C

        @inline(__always) func findLineEnd(from pos: Int) -> Int {
            var e = pos
            while e < len && units[e] != lf && units[e] != cr { e += 1 }
            return e
        }
        @inline(__always) func advancePastNewline(from pos: Int) -> Int {
            if pos >= len { return len }
            if units[pos] == cr && pos + 1 < len && units[pos + 1] == lf { return pos + 2 }
            if units[pos] == lf || units[pos] == cr { return pos + 1 }
            return pos
        }
        @inline(__always) func isHorizontalWS(_ u: UInt16) -> Bool { u == space || u == tab }

        var lineStart = 0
        while lineStart < len {
            if (ops & 0x3FF) == 0, shouldCancel?() == true { break }
            ops += 1
            let lineEnd = findLineEnd(from: lineStart)
            let contentStart = stripContainerPrefixes(units: units, from: lineStart, lineEnd: lineEnd)
            let nextLineStart = advancePastNewline(from: lineEnd)

            guard contentStart < lineEnd && units[contentStart] == lBracket else {
                lineStart = nextLineStart
                continue
            }

            // Scan label `[...]:` across at most maxReferenceLabelUnits, handling escapes and single-line breaks.
            var labelUnits: [UInt16] = []
            labelUnits.reserveCapacity(64)
            var p = contentStart + 1
            let labelLimit = min(len, contentStart + 1 + maxReferenceLabelUnits)
            var foundCloseColon = -1
            var curLineEnd = lineEnd
            while p < labelLimit {
                ops += 1
                if p == curLineEnd {
                    // Advance across single newline if next line is non-blank.
                    let afterNL = advancePastNewline(from: curLineEnd)
                    if afterNL >= len { break }
                    let nextEnd = findLineEnd(from: afterNL)
                    let nextContent = stripBlockquoteContinuationPrefix(units: units, from: afterNL, lineEnd: nextEnd)
                    var nonWS = nextContent
                    while nonWS < nextEnd && isHorizontalWS(units[nonWS]) { nonWS += 1 }
                    if nonWS >= nextEnd { break } // blank line terminates label
                    labelUnits.append(space)
                    p = nextContent
                    curLineEnd = nextEnd
                    continue
                }
                let ch = units[p]
                if ch == backslash && p + 1 < curLineEnd {
                    labelUnits.append(ch)
                    labelUnits.append(units[p + 1])
                    p += 2
                    continue
                }
                if ch == lBracket {
                    // Unescaped '[' is forbidden inside a CommonMark link label.
                    break
                }
                if ch == rBracket {
                    if p + 1 < curLineEnd && units[p + 1] == colon {
                        foundCloseColon = p + 1
                    }
                    break
                }
                labelUnits.append(ch)
                p += 1
            }

            guard foundCloseColon >= 0, !labelUnits.isEmpty else {
                lineStart = nextLineStart
                continue
            }

            let rawLabel = String(utf16CodeUnits: labelUnits, count: labelUnits.count)
            let key = normalizeReferenceLabel(rawLabel)
            guard !key.isEmpty else {
                lineStart = nextLineStart
                continue
            }

            // Skip optional horizontal whitespace and at most one newline after ':'.
            var destPos = foundCloseColon + 1
            var destLineEnd = curLineEnd
            while destPos < destLineEnd && isHorizontalWS(units[destPos]) { destPos += 1 }
            if destPos == destLineEnd {
                let afterNL = advancePastNewline(from: destLineEnd)
                if afterNL < len {
                    let nextEnd = findLineEnd(from: afterNL)
                    var nextContent = stripBlockquoteContinuationPrefix(units: units, from: afterNL, lineEnd: nextEnd)
                    while nextContent < nextEnd && isHorizontalWS(units[nextContent]) { nextContent += 1 }
                    if nextContent < nextEnd {
                        destPos = nextContent
                        destLineEnd = nextEnd
                    }
                }
            }

            if destPos < destLineEnd,
               let parsed = parseCommonMarkDestination(
                units: units,
                from: destPos,
                limit: destLineEnd,
                stopAtUnbalancedClosingParen: false,
                ops: &ops
               ) {
                let dest = stripMarkdownImageTitle(from: parsed.destination)
                if !dest.isEmpty && definitions[key] == nil {
                    definitions[key] = dest
                }
                lineStart = advancePastNewline(from: destLineEnd)
                continue
            }

            lineStart = nextLineStart
        }

        return definitions
    }

    /// Single-pass linear-time extraction of every image reference in the document:
    /// - Markdown inline images with balanced brackets in alt text (`![See [Fig 1]](pic.png)`)
    /// - Reference-style images (`![alt][ref]`, `![alt][]`, `![ref]`) including blockquotes, lists,
    ///   multi-line labels, escaped brackets, and Unicode reference case folding
    /// - HTML `<img src=...>` and `<source>/<img srcset=...>` via proper attribute tokenization
    private static func scanImagePathMatches(in content: String, shouldCancel: (() -> Bool)?) -> ScanStats {
        let maskResult = maskCodeAndCommentsWithStats(content, shouldCancel: shouldCancel)
        let masked = maskResult.masked
        var ops = maskResult.operations
        let nsContent = masked as NSString
        var pathMatches: [(location: Int, path: String)] = []

        // Single-pass O(N) bracket-stack & definition scan over UTF-16 code units.
        let units = Array(masked.utf16)
        let len = units.count
        let definitions = collectReferenceDefinitions(units: units, ops: &ops, shouldCancel: shouldCancel)

        let bang: UInt16 = 0x21
        let lBracket: UInt16 = 0x5B
        let rBracket: UInt16 = 0x5D
        let lParen: UInt16 = 0x28
        let backslash: UInt16 = 0x5C
        let lf: UInt16 = 0x0A
        let cr: UInt16 = 0x0D
        let space: UInt16 = 0x20
        let tab: UInt16 = 0x09

        /// Scans a CommonMark reference label starting right after `[` up to its closing `]`,
        /// allowing single newlines (with optional blockquote `> ` continuation prefixes) and `\]` escapes.
        func scanReferenceLabel(from start: Int) -> (text: String, closeIndex: Int)? {
            let limit = min(len, start + maxReferenceLabelUnits + 1)
            var out: [UInt16] = []
            var k = start
            while k < limit {
                ops += 1
                let ch = units[k]
                if ch == backslash && k + 1 < limit {
                    out.append(ch)
                    out.append(units[k + 1])
                    k += 2
                    continue
                }
                if ch == rBracket {
                    return (String(utf16CodeUnits: out, count: out.count), k)
                }
                if ch == lBracket {
                    return nil
                }
                if ch == lf || ch == cr {
                    let afterNL = (ch == cr && k + 1 < len && units[k + 1] == lf) ? k + 2 : k + 1
                    var nextEnd = afterNL
                    while nextEnd < len && units[nextEnd] != lf && units[nextEnd] != cr { nextEnd += 1 }
                    let stripped = stripBlockquoteContinuationPrefix(units: units, from: afterNL, lineEnd: nextEnd)
                    var nonWS = stripped
                    while nonWS < nextEnd && (units[nonWS] == space || units[nonWS] == tab) { nonWS += 1 }
                    if nonWS >= nextEnd { return nil } // blank line terminates label
                    out.append(space)
                    k = stripped
                    continue
                }
                out.append(ch)
                k += 1
            }
            return nil
        }

        var bracketStack: [(index: Int, isImage: Bool)] = []
        var lineHasContent = false
        var i = 0
        while i < len {
            if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
            ops += 1
            let u = units[i]

            if u == lf {
                if !lineHasContent {
                    // Blank line ends paragraph: clear unmatched bracket openers.
                    bracketStack.removeAll(keepingCapacity: true)
                }
                lineHasContent = false
                i += 1
                continue
            }
            if u != space && u != tab && u != cr && u != 0x3E {
                lineHasContent = true
            }

            if u == backslash {
                i += 2
                continue
            }
            if u == bang && i + 1 < len && units[i + 1] == lBracket {
                bracketStack.append((index: i, isImage: true))
                i += 2
                continue
            }
            if u == lBracket {
                bracketStack.append((index: i, isImage: false))
                i += 1
                continue
            }
            if u == rBracket, let opener = bracketStack.popLast() {
                if opener.isImage {
                    let closeBracket = i
                    let altStart = opener.index + 2
                    if closeBracket + 1 < len && units[closeBracket + 1] == lParen {
                        if let dest = parseInlineDestination(units: units, openParen: closeBracket + 1, ops: &ops) {
                            pathMatches.append((opener.index, dest))
                        }
                    } else if closeBracket + 1 < len && units[closeBracket + 1] == lBracket {
                        // Full or collapsed reference: `![alt][label]` or `![alt][]`
                        if (closeBracket - altStart) <= maxReferenceLabelUnits,
                           let scanned = scanReferenceLabel(from: closeBracket + 2) {
                            let altText = nsContent.substring(with: NSRange(location: altStart, length: closeBracket - altStart))
                            let key = normalizeReferenceLabel(scanned.text.isEmpty ? altText : scanned.text)
                            if let path = definitions[key] {
                                pathMatches.append((opener.index, path))
                            }
                        }
                    } else if (closeBracket - altStart) <= maxReferenceLabelUnits {
                        // Shortcut reference: `![label]`
                        let altText = nsContent.substring(with: NSRange(location: altStart, length: closeBracket - altStart))
                        let key = normalizeReferenceLabel(altText)
                        if let path = definitions[key] {
                            pathMatches.append((opener.index, path))
                        }
                    }
                }
                i += 1
                continue
            }
            i += 1
        }

        // Single-pass O(N) HTML tag & attribute tokenizer for `<img src/srcset>` and `<source srcset>`.
        extractHTMLImageAttributes(units: units, into: &pathMatches, ops: &ops, shouldCancel: shouldCancel)

        return ScanStats(matches: pathMatches, operations: ops)
    }

    /// Proper single-pass HTML start-tag attribute tokenizer.
    /// Correctly handles `>` inside quoted attribute values (`alt="a > b"`) and matches only
    /// exact attribute names (`src`, `srcset` — never `data-src` or `data-srcset`).
    private static func extractHTMLImageAttributes(
        units: [UInt16],
        into matches: inout [(location: Int, path: String)],
        ops: inout Int,
        shouldCancel: (() -> Bool)?
    ) {
        let len = units.count
        let lt: UInt16 = 0x3C
        let gt: UInt16 = 0x3E
        let slash: UInt16 = 0x2F
        let eq: UInt16 = 0x3D
        let dQuote: UInt16 = 0x22
        let sQuote: UInt16 = 0x27

        func isASCIIWS(_ u: UInt16) -> Bool {
            u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0C || u == 0x0D
        }
        func lowerASCII(_ u: UInt16) -> UInt16 {
            (u >= 0x41 && u <= 0x5A) ? (u + 32) : u
        }
        func isASCIIAlpha(_ u: UInt16) -> Bool {
            let l = lowerASCII(u)
            return l >= 0x61 && l <= 0x7A
        }
        func isAttrNameChar(_ u: UInt16) -> Bool {
            !isASCIIWS(u) && u != eq && u != gt && u != slash && u != dQuote && u != sQuote && u != lt
        }
        func matchTagName(at pos: Int) -> (kind: Int, next: Int)? {
            // 1 = img, 2 = source, 3 = image (SVG <image href / xlink:href>)
            if pos + 3 <= len
                && lowerASCII(units[pos]) == 0x69
                && lowerASCII(units[pos + 1]) == 0x6D
                && lowerASCII(units[pos + 2]) == 0x67 {
                let next = pos + 3
                if next < len && (isASCIIWS(units[next]) || units[next] == slash || units[next] == gt) {
                    return (1, next)
                }
            }
            if pos + 5 <= len
                && lowerASCII(units[pos]) == 0x69
                && lowerASCII(units[pos + 1]) == 0x6D
                && lowerASCII(units[pos + 2]) == 0x61
                && lowerASCII(units[pos + 3]) == 0x67
                && lowerASCII(units[pos + 4]) == 0x65 {
                let next = pos + 5
                if next < len && (isASCIIWS(units[next]) || units[next] == slash || units[next] == gt) {
                    return (3, next)
                }
            }
            if pos + 6 <= len
                && lowerASCII(units[pos]) == 0x73
                && lowerASCII(units[pos + 1]) == 0x6F
                && lowerASCII(units[pos + 2]) == 0x75
                && lowerASCII(units[pos + 3]) == 0x72
                && lowerASCII(units[pos + 4]) == 0x63
                && lowerASCII(units[pos + 5]) == 0x65 {
                let next = pos + 6
                if next < len && (isASCIIWS(units[next]) || units[next] == slash || units[next] == gt) {
                    return (2, next)
                }
            }
            return nil
        }

        // Monotonic next-`>` cursor guarantees O(N) total work even on adversarial inputs
        // with thousands of unterminated `<img ` / `<source ` / `<image ` openers.
        var cachedGT = -1
        func findNextGT(from start: Int) -> Int {
            if cachedGT >= start { return cachedGT }
            var k = max(start, cachedGT + 1)
            while k < len {
                ops += 1
                if (ops & 0x3FFF) == 0, shouldCancel?() == true { return len }
                if units[k] == gt {
                    cachedGT = k
                    return k
                }
                k += 1
            }
            cachedGT = len
            return len
        }

        let maxTagSpan = maxCandidateUnits * 4
        var i = 0
        while i < len {
            if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
            ops += 1
            guard units[i] == lt else { i += 1; continue }
            let tagLocation = i
            guard i + 1 < len, isASCIIAlpha(units[i + 1]), let (tagKind, afterName) = matchTagName(at: i + 1) else {
                i += 1
                continue
            }

            let nearestGT = findNextGT(from: afterName)
            if nearestGT >= len {
                // No closing `>` remains anywhere in the document.
                break
            }
            if nearestGT - tagLocation >= maxTagSpan {
                // Cannot close within tag budget; skip in O(1) without rescanning.
                i = afterName
                continue
            }

            var p = afterName
            let tagLimit = min(len, tagLocation + maxTagSpan)
            var foundSrc: String? = nil
            var foundSrcset: String? = nil
            var foundHref: String? = nil
            var closed = false
            var restartedAtLT: Int? = nil

            while p < tagLimit {
                if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
                ops += 1
                while p < tagLimit && (isASCIIWS(units[p]) || units[p] == slash) { p += 1; ops += 1 }
                guard p < tagLimit else { break }
                if units[p] == gt {
                    closed = true
                    p += 1
                    break
                }
                if units[p] == lt {
                    // Encountered a new unquoted tag start: abort this malformed tag and restart monotonically at `p`.
                    restartedAtLT = p
                    break
                }

                // Read attribute name.
                let nameStart = p
                while p < tagLimit && isAttrNameChar(units[p]) { p += 1; ops += 1 }
                let nameEnd = p
                if nameEnd == nameStart {
                    p += 1
                    continue
                }

                while p < tagLimit && isASCIIWS(units[p]) { p += 1; ops += 1 }
                guard p < tagLimit && units[p] == eq else {
                    // Boolean attribute without value.
                    continue
                }
                p += 1 // skip '='
                while p < tagLimit && isASCIIWS(units[p]) { p += 1; ops += 1 }
                guard p < tagLimit else { break }
                if units[p] == lt {
                    restartedAtLT = p
                    break
                }

                let valStart: Int
                let valEnd: Int
                if units[p] == dQuote || units[p] == sQuote {
                    let quote = units[p]
                    p += 1
                    valStart = p
                    while p < tagLimit && units[p] != quote {
                        if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
                        p += 1
                        ops += 1
                    }
                    valEnd = p
                    if p < tagLimit && units[p] == quote { p += 1 }
                } else {
                    valStart = p
                    while p < tagLimit && !isASCIIWS(units[p]) && units[p] != gt && units[p] != lt {
                        if (ops & 0x3FFF) == 0, shouldCancel?() == true { break }
                        p += 1
                        ops += 1
                    }
                    valEnd = p
                }

                let nameLen = nameEnd - nameStart
                let valLen = valEnd - valStart
                if valLen > 0 && valLen <= maxCandidateUnits {
                    if nameLen == 3
                        && lowerASCII(units[nameStart]) == 0x73
                        && lowerASCII(units[nameStart + 1]) == 0x72
                        && lowerASCII(units[nameStart + 2]) == 0x63 {
                        if tagKind == 1 && foundSrc == nil {
                            foundSrc = String(utf16CodeUnits: Array(units[valStart..<valEnd]), count: valLen)
                        }
                    } else if nameLen == 6
                        && lowerASCII(units[nameStart]) == 0x73
                        && lowerASCII(units[nameStart + 1]) == 0x72
                        && lowerASCII(units[nameStart + 2]) == 0x63
                        && lowerASCII(units[nameStart + 3]) == 0x73
                        && lowerASCII(units[nameStart + 4]) == 0x65
                        && lowerASCII(units[nameStart + 5]) == 0x74 {
                        if (tagKind == 1 || tagKind == 2) && foundSrcset == nil {
                            foundSrcset = String(utf16CodeUnits: Array(units[valStart..<valEnd]), count: valLen)
                        }
                    } else if tagKind == 3 && foundHref == nil {
                        let isHref = nameLen == 4
                            && lowerASCII(units[nameStart]) == 0x68
                            && lowerASCII(units[nameStart + 1]) == 0x72
                            && lowerASCII(units[nameStart + 2]) == 0x65
                            && lowerASCII(units[nameStart + 3]) == 0x66
                        let isXlinkHref = nameLen == 10
                            && lowerASCII(units[nameStart]) == 0x78
                            && lowerASCII(units[nameStart + 1]) == 0x6C
                            && lowerASCII(units[nameStart + 2]) == 0x69
                            && lowerASCII(units[nameStart + 3]) == 0x6E
                            && lowerASCII(units[nameStart + 4]) == 0x6B
                            && units[nameStart + 5] == 0x3A
                            && lowerASCII(units[nameStart + 6]) == 0x68
                            && lowerASCII(units[nameStart + 7]) == 0x72
                            && lowerASCII(units[nameStart + 8]) == 0x65
                            && lowerASCII(units[nameStart + 9]) == 0x66
                        if isHref || isXlinkHref {
                            foundHref = String(utf16CodeUnits: Array(units[valStart..<valEnd]), count: valLen)
                        }
                    }
                }
                if p >= tagLimit { break }
            }

            if closed {
                if let rawSrc = foundSrc {
                    let decoded = decodeHTMLEntities(rawSrc).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !decoded.isEmpty {
                        matches.append((tagLocation, decoded))
                    }
                }
                if let rawSrcset = foundSrcset {
                    let decoded = decodeHTMLEntities(rawSrcset)
                    for candidate in extractSrcsetURLs(from: decoded) {
                        matches.append((tagLocation, candidate))
                    }
                }
                if let rawHref = foundHref {
                    let decoded = decodeHTMLEntities(rawHref).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !decoded.isEmpty {
                        matches.append((tagLocation, decoded))
                    }
                }
                i = p
            } else if let restart = restartedAtLT {
                i = restart
            } else {
                // Advance monotonically past the scanned invalid span so characters are never revisited.
                i = max(afterName, p)
            }
        }
    }

    /// Parses `( <dest> | dest [title] )` starting at `openParen` following CommonMark rules,
    /// including balanced parentheses in paths and `"..."` / `'...'` / `(...)` titles.
    static func parseInlineDestination(units: [UInt16], openParen: Int, ops: inout Int) -> String? {
        let len = units.count
        let limit = min(len, openParen + maxCandidateUnits + 256)
        var p = openParen + 1
        func isWS(_ u: UInt16) -> Bool { u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0D }
        while p < limit && isWS(units[p]) { p += 1; ops += 1 }
        guard p < limit,
              let parsed = parseCommonMarkDestination(
                units: units,
                from: p,
                limit: limit,
                stopAtUnbalancedClosingParen: true,
                ops: &ops
              ) else { return nil }
        let destination = parsed.destination
        p = parsed.nextIndex

        while p < limit && isWS(units[p]) { p += 1; ops += 1 }
        guard p < limit else { return nil }
        if units[p] == 0x29 {
            return destination
        }

        // Optional CommonMark title: `"..."`, `'...'`, or `(...)`
        let openQuote = units[p]
        let closeQuote: UInt16
        if openQuote == 0x22 { closeQuote = 0x22 }       // "
        else if openQuote == 0x27 { closeQuote = 0x27 }  // '
        else if openQuote == 0x28 { closeQuote = 0x29 }  // ( -> )
        else { return nil }

        p += 1
        var titleParenDepth = 0
        while p < limit {
            ops += 1
            let u = units[p]
            if u == 0x5C && p + 1 < limit { p += 2; continue }
            if openQuote == 0x28 {
                if u == 0x28 { titleParenDepth += 1 }
                else if u == 0x29 {
                    if titleParenDepth == 0 { p += 1; break }
                    titleParenDepth -= 1
                }
            } else if u == closeQuote {
                p += 1
                break
            }
            p += 1
        }
        while p < limit && isWS(units[p]) { p += 1; ops += 1 }
        guard p < limit && units[p] == 0x29 else { return nil }
        return destination
    }

    private static let namedHTMLEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "nbsp": "\u{00A0}", "num": "#", "quest": "?", "percnt": "%",
        "sol": "/", "bsol": "\\", "colon": ":", "comma": ",", "period": ".",
        "plus": "+", "equals": "=", "lpar": "(", "rpar": ")",
        "lsqb": "[", "rsqb": "]", "lbrace": "{", "rbrace": "}",
        "excl": "!", "dollar": "$", "ast": "*", "lowbar": "_",
        "verbar": "|", "tilde": "~", "commat": "@", "circ": "^",
        "copy": "\u{00A9}", "reg": "\u{00AE}", "trade": "\u{2122}",
        "ndash": "\u{2013}", "mdash": "\u{2014}", "hellip": "\u{2026}",
    ]

    /// Decodes a single HTML character reference starting at `chars[start] == "&"`.
    /// Returns the decoded text and the index immediately after `;`, or nil if invalid.
    private static func decodeOneHTMLEntity(in chars: [Character], at start: Int) -> (decoded: String, nextIndex: Int)? {
        guard start + 2 < chars.count, chars[start] == "&" else { return nil }
        let limit = min(chars.count, start + 16)
        var semi = start + 1
        while semi < limit && chars[semi] != ";" && chars[semi] != "&" {
            semi += 1
        }
        guard semi < limit, chars[semi] == ";", semi > start + 1 else { return nil }
        let body = String(chars[(start + 1)..<semi])
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let code: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                let hex = String(digits.dropFirst())
                code = !hex.isEmpty && hex.count <= 6 ? UInt32(hex, radix: 16) : nil
            } else {
                let dec = String(digits)
                code = !dec.isEmpty && dec.count <= 7 ? UInt32(dec, radix: 10) : nil
            }
            guard let code, code > 0, let scalar = UnicodeScalar(code) else { return nil }
            return (String(scalar), semi + 1)
        }
        if let mapped = namedHTMLEntities[body] ?? namedHTMLEntities[body.lowercased()] {
            return (mapped, semi + 1)
        }
        return nil
    }

    /// Single-pass HTML character-reference decoder (never double-decodes `&amp;#35;`).
    static func decodeHTMLEntities(_ value: String) -> String {
        guard value.contains("&") else { return value }
        let chars = Array(value)
        var out = ""
        out.reserveCapacity(value.count)
        var i = 0
        while i < chars.count {
            if chars[i] == "&", let (decoded, next) = decodeOneHTMLEntity(in: chars, at: i) {
                out.append(decoded)
                i = next
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    private static let markdownEscapableChars = Set(##"!"#$%&'()*+,-./:;<=>?@[\]^_`{|}~ "##)

    /// Single-pass CommonMark destination decoder: unescapes backslash-escaped ASCII punctuation
    /// and decodes unescaped HTML character references in one pass (matching markdown-it).
    private static func unescapeMarkdownDestination(_ raw: String) -> String {
        guard raw.contains("\\") || raw.contains("&") else { return raw }
        let chars = Array(raw)
        var out = ""
        out.reserveCapacity(raw.count)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count, markdownEscapableChars.contains(chars[i + 1]) {
                out.append(chars[i + 1])
                i += 2
            } else if c == "&", let (decoded, next) = decodeOneHTMLEntity(in: chars, at: i) {
                out.append(decoded)
                i = next
            } else {
                out.append(c)
                i += 1
            }
        }
        return out
    }

    /// Implements the WHATWG HTML `srcset` parsing algorithm:
    /// https://html.spec.whatwg.org/multipage/images.html#parse-a-srcset-attribute
    static func extractSrcsetURLs(from srcset: String) -> [String] {
        var urls: [String] = []
        let scalars = Array(srcset.unicodeScalars)
        let len = scalars.count
        func isASCIIWS(_ s: Unicode.Scalar) -> Bool {
            s == " " || s == "\t" || s == "\n" || s == "\r" || s == "\u{0C}"
        }
        var i = 0
        while i < len {
            // 1. Skip leading ASCII whitespace and commas.
            while i < len && (isASCIIWS(scalars[i]) || scalars[i] == ",") {
                i += 1
            }
            if i >= len { break }

            // 2. Collect non-ASCII-whitespace characters as URL (internal commas stay intact!).
            let urlStart = i
            while i < len && !isASCIIWS(scalars[i]) {
                i += 1
            }
            var urlEnd = i

            // 3. If URL ends with comma(s), strip all trailing commas and emit candidate with empty descriptors.
            if urlEnd > urlStart && scalars[urlEnd - 1] == "," {
                while urlEnd > urlStart && scalars[urlEnd - 1] == "," {
                    urlEnd -= 1
                }
                if urlEnd > urlStart {
                    urls.append(String(String.UnicodeScalarView(scalars[urlStart..<urlEnd])))
                }
                continue
            }

            let url = String(String.UnicodeScalarView(scalars[urlStart..<urlEnd]))

            // 4. Parse descriptors (tracking parentheses) until unparenthesized comma or EOF.
            while i < len && isASCIIWS(scalars[i]) { i += 1 }
            var inParens = false
            while i < len {
                let s = scalars[i]
                if !inParens {
                    if s == "," {
                        i += 1
                        break
                    } else if s == "(" {
                        inParens = true
                    }
                } else if s == ")" {
                    inParens = false
                }
                i += 1
            }

            if !url.isEmpty {
                urls.append(url)
            }
        }
        return urls
    }

    private static func extractAbsoluteLocalPath(from rawPath: String) -> String? {
        let stripped = stripLocalImageSuffix(rawPath)
        if stripped.hasPrefix("/") {
            guard !stripped.hasPrefix("//") else { return nil }
            return decodePercentEscapesLenient(stripped)
        }
        let lowercased = stripped.lowercased()
        if lowercased.hasPrefix("file://") {
            var remainder = String(stripped.dropFirst("file://".count))
            if remainder.lowercased().hasPrefix("localhost/") {
                remainder = String(remainder.dropFirst("localhost".count))
            }
            guard remainder.hasPrefix("/") else { return nil }
            return decodePercentEscapesLenient(remainder)
        }
        return nil
    }

    private static func canonicalizeOSRootPrefix(_ path: String) -> String {
        for prefix in ["/tmp/", "/var/", "/etc/"] {
            if path.hasPrefix(prefix) {
                return "/private" + path
            }
        }
        return path
    }

    private static func relativeComponents(
        of targetComponents: [String],
        under rootComponents: [String]
    ) -> [String]? {
        guard targetComponents.count > rootComponents.count,
              targetComponents.starts(with: rootComponents) else { return nil }
        return Array(targetComponents.dropFirst(rootComponents.count))
    }

    private static func resolveAndBudget(
        matches: [(location: Int, path: String)],
        canonicalBaseDirectory: URL,
        folderPairs: [(rawComponents: [String], canonicalRoot: URL, canonicalComponents: [String])],
        limits: Limits,
        shouldCancel: (() -> Bool)?
    ) -> [LocalImageReference] {
        var seenPaths = Set<String>()
        var authorizedByCanonicalURL: [URL: AuthorizedLocalResource] = [:]
        var totalBytes: UInt64 = 0
        var results: [LocalImageReference] = []
        let baseComponents = canonicalBaseDirectory.pathComponents

        for match in matches.sorted(by: { $0.location < $1.location }) {
            if shouldCancel?() == true { break }
            guard seenPaths.insert(match.path).inserted else { continue }

            let trustedRoot: URL
            let relComponents: [String]
            let canonicalURL: URL

            if let absolutePath = extractAbsoluteLocalPath(from: match.path) {
                guard !folderPairs.isEmpty else { continue }
                let rawURL = URL(fileURLWithPath: absolutePath).standardizedFileURL
                let rawComponents = rawURL.pathComponents
                let osNormalizedComponents = URL(fileURLWithPath: canonicalizeOSRootPrefix(rawURL.path)).standardizedFileURL.pathComponents

                var matched: (root: URL, rel: [String])? = nil
                for pair in folderPairs {
                    if let rel = relativeComponents(of: rawComponents, under: pair.rawComponents) {
                        matched = (pair.canonicalRoot, rel)
                        break
                    }
                    if let rel = relativeComponents(of: rawComponents, under: pair.canonicalComponents) {
                        matched = (pair.canonicalRoot, rel)
                        break
                    }
                    if let rel = relativeComponents(of: osNormalizedComponents, under: pair.canonicalComponents) {
                        matched = (pair.canonicalRoot, rel)
                        break
                    }
                }
                guard let matched else { continue }
                trustedRoot = matched.root
                relComponents = matched.rel
                var rebuilt = trustedRoot
                for c in relComponents { rebuilt.appendPathComponent(c) }
                canonicalURL = rebuilt.standardizedFileURL
            } else {
                guard shouldInline(match.path) else { continue }
                let stripped = stripLocalImageSuffix(match.path)
                let normalizedURL = resolveImageURL(stripped, relativeTo: canonicalBaseDirectory).standardizedFileURL
                let targetComponents = normalizedURL.pathComponents
                var commonCount = 0
                let maxCommon = min(baseComponents.count, targetComponents.count)
                while commonCount < maxCommon && baseComponents[commonCount] == targetComponents[commonCount] {
                    commonCount += 1
                }
                // Never treat the file itself as the common root.
                if commonCount == targetComponents.count && commonCount > 1 {
                    commonCount -= 1
                }
                guard commonCount >= 1, commonCount < targetComponents.count else { continue }
                let rootPath = NSString.path(withComponents: Array(targetComponents.prefix(commonCount)))
                trustedRoot = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
                relComponents = Array(targetComponents.dropFirst(commonCount))
                canonicalURL = normalizedURL
            }

            guard let mime = mimeType(for: canonicalURL) else { continue }

            if let existing = authorizedByCanonicalURL[canonicalURL] {
                results.append(LocalImageReference(location: match.location, path: match.path, resource: existing))
                continue
            }

            // Descriptor-safe stat with O_NOFOLLOW from `/` through trusted root and every relative component.
            let statInfo: (identity: FileIdentity, size: UInt64, stat: stat, rootIdentity: FileIdentity)
            do {
                statInfo = try BoundedFileReader.statSecureNoFollow(
                    relativeTo: trustedRoot,
                    relativeComponents: relComponents
                )
            } catch {
                LocalResourceDiagnostics.log(error, operation: "image-stat")
                continue
            }

            let bytes = statInfo.size
            guard authorizedByCanonicalURL.count < limits.maxImageCount,
                  bytes <= limits.maxImageBytes,
                  bytes <= limits.maxTotalBytes,
                  totalBytes <= limits.maxTotalBytes - bytes else {
                LocalResourceDiagnostics.log(CocoaError(.fileReadTooLarge), operation: "image-budget")
                continue
            }

            let resource = AuthorizedLocalResource(
                canonicalURL: canonicalURL,
                trustedRootURL: trustedRoot,
                relativeComponents: relComponents,
                identity: statInfo.identity,
                rootIdentity: statInfo.rootIdentity,
                size: bytes,
                mimeType: mime,
                modifiedSec: statInfo.stat.st_mtimespec.tv_sec,
                modifiedNsec: statInfo.stat.st_mtimespec.tv_nsec,
                changedSec: statInfo.stat.st_ctimespec.tv_sec,
                changedNsec: statInfo.stat.st_ctimespec.tv_nsec
            )
            authorizedByCanonicalURL[canonicalURL] = resource
            totalBytes += bytes
            results.append(LocalImageReference(location: match.location, path: match.path, resource: resource))
        }

        return results
    }

    /// Why Quick Look leaves a local image of this document out, when the reason is known:
    /// the image is outside the folders the extension can read, it is named by an absolute
    /// path (Quick Look shows document-relative images only), or the file does not exist.
    /// Returns the most useful one when several apply, or nil when none does.
    static func unreadableImageCause(from markdownURL: URL, content: String, readableRoots: [URL]) -> UnreadableImageCause? {
        let base = markdownURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let matches = scanImagePathMatches(in: content, shouldCancel: nil).matches
        return computeUnreadableImageCause(
            matches: matches,
            canonicalBaseDirectory: base,
            readableRoots: readableRoots,
            shouldCancel: nil
        )
    }

    private static func computeUnreadableImageCause(
        matches: [(location: Int, path: String)],
        canonicalBaseDirectory: URL,
        readableRoots: [URL],
        shouldCancel: (() -> Bool)?
    ) -> UnreadableImageCause? {
        let roots = readableRoots.map { $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        var causes = Set<UnreadableImageCause>()
        for match in matches {
            if shouldCancel?() == true { break }
            let lowercased = match.path.lowercased()
            if match.path.isEmpty || match.path.hasPrefix("//")
                || ["http://", "https://", "data:"].contains(where: { lowercased.hasPrefix($0) }) { continue }
            if let absolutePath = extractAbsoluteLocalPath(from: match.path) {
                if mimeType(for: URL(fileURLWithPath: absolutePath)) != nil {
                    causes.insert(.absolutePath)
                }
                continue
            }
            let stripped = stripLocalImageSuffix(match.path)
            let imageURL = resolveImageURL(stripped, relativeTo: canonicalBaseDirectory).standardizedFileURL
            guard mimeType(for: imageURL) != nil else { continue }
            let resolvedTarget = imageURL.resolvingSymlinksInPath().standardizedFileURL
            if !roots.isEmpty && (!roots.contains(where: { imageURL.pathComponents.starts(with: $0) })
                                  || !roots.contains(where: { resolvedTarget.pathComponents.starts(with: $0) })) {
                causes.insert(.outsideReadableFolders)
            } else if isMissingFile(at: imageURL) {
                causes.insert(.notFound)
            }
        }
        return UnreadableImageCause.allCases.first(where: causes.contains)
    }

    /// Distinguishes genuinely absent paths (ENOENT/ENOTDIR) from permission or sandbox errors (EACCES/EPERM).
    private static func isMissingFile(at url: URL) -> Bool {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return stat(path, &st)
        }
        return rc != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    /// The folders the sandboxed Quick Look extension may read: the user's home folder.
    /// (In the sandbox, NSHomeDirectory() is the extension's container, not the home folder.)
    static var quickLookReadableRoots: [URL] {
        guard let entry = getpwuid(getuid()), let home = entry.pointee.pw_dir else { return [] }
        return [URL(fileURLWithPath: String(cString: home), isDirectory: true)]
    }

    private static func stripMarkdownImageTitle(from reference: String) -> String {
        var path = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("<"), let end = path.firstIndex(of: ">") {
            return unescapeMarkdownDestination(String(path[path.index(after: path.startIndex)..<end]))
        }
        if let range = path.range(of: #"\s+(?:"[^"]*"|'[^']*'|\([^)]*\))$"#, options: .regularExpression) {
            path.removeSubrange(range)
        }
        return unescapeMarkdownDestination(path)
    }

    private static func shouldInline(_ imagePath: String) -> Bool {
        let lowercasedPath = imagePath.lowercased()
        return !imagePath.isEmpty
            && !lowercasedPath.hasPrefix("http://")
            && !lowercasedPath.hasPrefix("https://")
            && !lowercasedPath.hasPrefix("data:")
            && !lowercasedPath.hasPrefix("file://")
            && !imagePath.hasPrefix("/")
    }

    private static func resolveImageURL(_ imagePath: String, relativeTo baseDirectory: URL) -> URL {
        var normalizedPath = decodePercentEscapesLenient(imagePath)
        if normalizedPath.hasPrefix("./") {
            normalizedPath = String(normalizedPath.dropFirst(2))
        }

        var imageURL = baseDirectory
        for component in normalizedPath.split(separator: "/") {
            if component == ".." {
                imageURL.deleteLastPathComponent()
            } else if component != "." {
                imageURL.appendPathComponent(String(component))
            }
        }
        return imageURL
    }
}

/// Never publish document paths or error userInfo in diagnostic logs.
enum LocalResourceDiagnostics {
    static func category(_ error: Error) -> String {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain {
            switch e.code {
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return "permission-denied"
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return "missing-file"
            case NSFileReadTooLargeError: return "resource-limit"
            default: break
            }
        }
        if e.domain == NSPOSIXErrorDomain {
            if e.code == 1 || e.code == 13 { return "permission-denied" }
            if e.code == 2 { return "missing-file" }
        }
        return "read-failed"
    }
    static func log(_ error: Error, operation: String) {
        let e = error as NSError
        os_log("Local image failure operation=%{public}@ reason=%{public}@ domain=%{public}@ code=%{public}ld",
               log: OSLog(subsystem: "com.markdownquicklook.app", category: "LocalResources"),
               type: .error, operation, category(error), e.domain, e.code)
    }
}
